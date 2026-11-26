# The prepared shell supplies the 100 MHz Role and native DDR/PCIe clocks.
# Cut single-bit CDCs only at the first synchronizer stage.
set rivet_bridge {*rivet_a1_ddr:ddr_bridge*}
foreach signal {request_meta response_meta write_meta online_meta ready_meta} {
    set stage [get_registers -nowarn "${rivet_bridge}|${signal}"]
    if {[get_collection_size $stage] == 0} {
        error "Rivet DDR synchronizer endpoint is missing: $signal"
    }
    set_false_path -to $stage
}

# These direct payload nets are held through the synchronized round trip.
# Capture is at least two destination periods after the first synchronizer
# edge (7.504 ns on DDR, 20 ns on Role). Keep a 5 ns physical routing bound
# with margin for register timing, without assuming phase-aligned clocks.
foreach {source sink} {request_hold request_capture response_hold response_capture} {
    set launch [get_registers -nowarn "${rivet_bridge}|${source}*"]
    set capture [get_registers -nowarn "${rivet_bridge}|${sink}*"]
    if {[get_collection_size $launch] == 0 || [get_collection_size $capture] == 0} {
        error "Rivet DDR mailbox endpoint is missing: $source -> $sink"
    }
    set_net_delay -from $launch -to $capture -max 5.000
    set_false_path -from $launch -to $capture
}

# Reset assertion is asynchronous only at the two local release chains.
set rivet_reset_pins [get_pins -compatibility_mode -nocase -nowarn {
    *rivet_a1_ddr:ddr_bridge*|role_release[*]|clrn
    *rivet_a1_ddr:ddr_bridge*|role_release[*]|prn
    *rivet_a1_ddr:ddr_bridge*|native_release[*]|clrn
    *rivet_a1_ddr:ddr_bridge*|native_release[*]|prn
}]
if {[get_collection_size $rivet_reset_pins] > 0} {
    set_false_path -to $rivet_reset_pins
}
