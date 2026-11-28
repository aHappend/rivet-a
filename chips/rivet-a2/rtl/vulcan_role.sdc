# The shell owns the clocks. Payloads cross only through acknowledged dual-clock RAMs.
foreach {source first_stage} {
    request {req_sync[0]}
    ack {ack_sync[0]}
    native_online {online_sync[0]}
} {
    set src [get_keepers "*rivet_a2_ddr:*|$source"]
    set dst [get_keepers "*rivet_a2_ddr:*|$first_stage"]
    if {[get_collection_size $src] != 1 || [get_collection_size $dst] != 1} {
        error "RIVET-A2 DDR CDC endpoint did not bind: $source -> $first_stage"
    }
    set_false_path -from $src -to $dst
    set_net_delay -from $src -to $dst -max 5.000
}

set role_release_pins [get_pins -compatibility_mode -nocase \
    {*rivet_a2_reset_bridge:*|release_sync[*]|clrn *rivet_a2_reset_bridge:*|release_sync[*]|prn}]
if {[get_collection_size $role_release_pins] == 0} {
    error "RIVET-A2 reset synchronizer pins did not bind"
}
set_false_path -to $role_release_pins
