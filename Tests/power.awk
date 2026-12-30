# No boot IDs or process information in the drill log.
$2 == ("boot=" prior) && $5 == "action=shutdown" {
    print "Prior shutdown:", $3, $4, $5, $6, $7, $8, $9
    if ($4 != "level=critical" || $3 !~ /^tick=[0-9]+$/ || $7 !~ /^free=[0-9]+$/ ||
        $8 !~ /^data=[0-9]+$/ || $9 !~ /^apfs=[0-9]+$/) { invalid = 1; next }
    free = substr($7, 6) + 0
    data = substr($8, 6) + 0
    apfs = substr($9, 6) + 0
    if (free <= 0 || free > 15000000000 || free != (data < apfs ? data : apfs)) { invalid = 1; next }
    key = $3 " " $7 " " $8 " " $9
    if ($6 == "power=dispatched" && !started) started = key
    else if ($6 == "power=accepted" && started == key && !accepted) accepted = 1
    else invalid = 1
}
END {
    if (invalid || !started) exit 1
    if (accepted) exit 0
    if (host_stop != 1) exit 1
    print "Command exit status unobserved; external guest stop confirmed"
}
