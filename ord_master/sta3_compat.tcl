# SPDX-License-Identifier: Apache-2.0
#
# OpenSTA modes/scenes compatibility shim for LibreLane + difetto.
#
# OpenROAD master bundles a fork of OpenSTA whose multi-mode/multi-corner
# rework replaced the corner API that LibreLane's scripts are written
# against. A LibreLane "corner" maps 1:1 onto a scene, so this file
# re-implements the old spellings on top of define_scene:
#
#   define_corners a b c      -> record names, then one define_scene each
#   read_liberty -corner X f  -> read_liberty f, remembering f belongs to X
#   <sta cmd> -corner X       -> <sta cmd> -scene X   (-scenes for
#                                report_checks, which takes a list)
#
# Scenes must be defined after their Liberty files are read, so the
# per-corner libraries are buffered and the scenes are created in a
# finalize pass wrapped around read_pnr_libs / read_timing_info.
#
# OpenROAD's own commands (set_wire_rc, set_layer_rc, ...) already accept
# -corner and alias it to -scene themselves in ord::scene_from_corner_arg,
# so they are deliberately left alone.
#
# The whole file is inert on an OpenSTA build that still has
# define_corners, so one scripts tree serves both OpenROAD versions.

if { [llength [info commands ::define_corners]] == 0 } {
    namespace eval lln_sta3 {
        variable corner_names [list]
        variable corner_libs [dict create]

        # Pure-OpenSTA commands whose -corner became -scene/-scenes, built
        # from the arg specs OpenSTA records for its own help rather than
        # hand-listed, so a command LibreLane passes -corner to cannot be
        # missed. Commands that still accept -corner (OpenROAD's own, which
        # alias it in ord::scene_from_corner_arg) are skipped.
        variable scene_flag [dict create]

        proc build_table {} {
            variable scene_flag
            foreach cmd [array names ::sta::cmd_args] {
                set spec $::sta::cmd_args($cmd)
                if { [string first "-corner" $spec] >= 0 } {
                    continue
                }
                if { [string first "-scenes" $spec] >= 0 } {
                    dict set scene_flag $cmd -scenes
                } elseif { [string first "-scene" $spec] >= 0 } {
                    dict set scene_flag $cmd -scene
                }
            }
            # Scene-takers that register no arg spec, so the scan cannot see
            # them. Each parses keys {-scene} (OpenSTA search/Search.tcl).
            foreach cmd {worst_slack worst_negative_slack total_negative_slack} {
                dict set scene_flag $cmd -scene
            }
            # Handled separately: the corner is buffered, not forwarded.
            dict unset scene_flag read_liberty
        }

        # ------------------------------------------------------------------
        # -corner -> -scene / -scenes
        # ------------------------------------------------------------------
        proc translate {cmd args} {
            variable scene_flag
            set flag [dict get $scene_flag $cmd]
            set out [list]
            foreach a $args {
                if { $a eq "-corner" } {
                    lappend out $flag
                } else {
                    lappend out $a
                }
            }
            return [::lln_sta3::base_$cmd {*}$out]
        }

        # ------------------------------------------------------------------
        # define_corners: remember the names; the scenes themselves cannot
        # be created until their Liberty files have been read.
        # ------------------------------------------------------------------
        proc define_corners {args} {
            variable corner_names
            variable corner_libs
            set corner_names [list]
            set corner_libs [dict create]
            foreach corner $args {
                lappend corner_names $corner
            }
            return
        }

        # ------------------------------------------------------------------
        # read_liberty: strip -corner, read the file, remember the pairing.
        # ------------------------------------------------------------------
        proc read_liberty {args} {
            variable corner_names
            variable corner_libs
            set corner ""
            set out [list]
            set n [llength $args]
            for {set i 0} {$i < $n} {incr i} {
                set a [lindex $args $i]
                if { $a eq "-corner" } {
                    incr i
                    set corner [lindex $args $i]
                    continue
                }
                lappend out $a
            }
            set result [::lln_sta3::base_read_liberty {*}$out]
            if { $corner ne "" } {
                # define_scene matches a Liberty library by the same filename
                # read_liberty was given, so record the argument verbatim.
                dict lappend corner_libs $corner [lindex $out end]
                if { [lsearch -exact $corner_names $corner] < 0 } {
                    lappend corner_names $corner
                }
            }
            return $result
        }

        # ------------------------------------------------------------------
        # Create one scene per corner, once its libraries are all read.
        # ------------------------------------------------------------------
        proc finalize {} {
            variable corner_names
            variable corner_libs
            foreach corner $corner_names {
                if { [::sta::find_scene $corner] ne "NULL" } {
                    continue
                }
                if { [dict exists $corner_libs $corner] } {
                    ::define_scene $corner -liberty [dict get $corner_libs $corner]
                } else {
                    ::define_scene $corner
                }
            }
            # Old OpenSTA left the first corner current; mirror that so steps
            # that do not select a corner see the same libraries as before.
            if { [llength $corner_names] } {
                ::set_scene [lindex $corner_names 0]
            }
            return
        }

        proc finalizing {cmd args} {
            set result [::lln_sta3::base_$cmd {*}$args]
            ::lln_sta3::finalize
            return $result
        }

        proc names {} {
            variable corner_names
            if { [llength $corner_names] } {
                return $corner_names
            }
            set out [list]
            foreach scene [::sta::scenes] {
                lappend out [::sta::scene_property $scene name]
            }
            return $out
        }
    }

    # Install the -corner translators.
    ::lln_sta3::build_table
    foreach _lln_cmd [dict keys $::lln_sta3::scene_flag] {
        if { [llength [info commands ::$_lln_cmd]] } {
            rename ::$_lln_cmd ::lln_sta3::base_$_lln_cmd
            interp alias {} ::$_lln_cmd {} ::lln_sta3::translate $_lln_cmd
        }
    }
    unset -nocomplain _lln_cmd

    rename ::read_liberty ::lln_sta3::base_read_liberty
    interp alias {} ::read_liberty {} ::lln_sta3::read_liberty
    interp alias {} ::define_corners {} ::lln_sta3::define_corners

    # Define the scenes once LibreLane has finished reading libraries.
    foreach _lln_proc {read_pnr_libs read_timing_info} {
        if { [llength [info procs ::$_lln_proc]] } {
            rename ::$_lln_proc ::lln_sta3::base_$_lln_proc
            interp alias {} ::$_lln_proc {} ::lln_sta3::finalizing $_lln_proc
        }
    }
    unset -nocomplain _lln_proc

    # LibreLane's own OpenSTA-3 detection assumes sta::scenes yields names and
    # sta::set_cmd_scene takes one; in this fork both are scene objects.
    proc ::lln::get_corner_names {} {
        return [::lln_sta3::names]
    }

    proc ::lln::get_corner_dict {} {
        set result [dict create]
        foreach corner [::lln_sta3::names] {
            # dump_rc.tcl hands these to est::* bindings, which want objects.
            dict set result $corner [::sta::find_scene $corner]
        }
        return $result
    }

    proc ::lln::set_sta_cmd_corner {corner_name} {
        ::set_scene $corner_name
    }
}
