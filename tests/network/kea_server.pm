# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: kea
# Summary: Basic kea test
# - configure Kea dhcp4 with predefined config file
# - start the Kea dhcp4 server and validate the config file
# - enable DHCP on the client and reload network settings
# - verify client assigned IP is within the pool
# - verify client assigned IP changed from pre-set IP
# - check the Kea lease file
# - check the Kea logs for full DHCP handshake
# Maintainer: QE Core <qe-core@suse.de>

use Mojo::Base 'consoletest';
use testapi;
use lockapi;
use utils qw(zypper_call systemctl write_sut_file);
use network_utils 'iface';
use serial_terminal 'select_serial_terminal';
use version_utils qw(is_sle is_tumbleweed package_version_cmp);
use package_utils 'install_package';

sub run {
    my ($self) = @_;
    select_serial_terminal;
    delete $bmwqemu::vars{_SKIP_POST_FAIL_HOOKS};

    $self->run_normal_dns_test;

    my $server_nic = iface();
    my $config = 'network_bonding/kea-dhcp4.conf';
    install_package('kea', trup_reboot => 1);
    mutex_create('kea_server_ready');
    barrier_create('kea_dhcp', 2);

    assert_script_run("curl -v -o /etc/kea/kea-dhcp4.conf " . data_url($config));
    assert_script_run("sed -i 's/\"eth0\"/\"$server_nic\"/' /etc/kea/kea-dhcp4.conf") unless $server_nic eq 'eth0';
    assert_script_run("kea-dhcp4 -t /etc/kea/kea-dhcp4.conf", fail_message => 'Kea dhcp4 config invalid');

    my $kea_version = script_output("rpm -q --qf '%{version}' kea");
    my $package = (package_version_cmp($kea_version, '2.6.3') >= 0) ? 'kea-dhcp4' : 'kea';
    systemctl("enable --now $package");
    systemctl("is-active $package");

    barrier_wait('kea_dhcp');

    my $lease_file = '/var/lib/kea/kea-leases4.csv';
    record_info("Lease file", script_output("cat $lease_file"));
    die("Lease file only has header, no lease assigned") if script_output("wc -l < $lease_file") < 2;
    my $dhcp_log = script_output("grep -E 'DHCP(DISCOVER|OFFER|REQUEST|ACK)' /var/log/kea/kea.log");
    record_info("DHCP handshake", $dhcp_log);
    assert_script_run("grep -Pz '(?s)(?=.*DHCPDISCOVER)(?=.*DHCPOFFER)(?=.*DHCPREQUEST)(?=.*DHCPACK)' /var/log/kea/kea.log", fail_message => "Missing one or more DHCP handshake keywords in kea log");

    $self->collect_and_upload_all_logs;
}

sub run_post_fail {
    my ($self, $msg) = @_;
    delete $bmwqemu::vars{_SKIP_POST_FAIL_HOOKS};
    return $self->SUPER::run_post_fail($msg);
}

sub run_normal_dns_test {
    my ($self) = @_;
    my $target = is_sle ? 'updates.suse.com' : 'download.opensuse.org';
    my $script = <<"EOF";
#!/bin/bash
log="/tmp/kea_server_all_logs.log"
exec >> "\$log" 2>&1

echo "=========================================="
echo "=== Interface Link Down/Up vs 30s Timeout Test ==="
echo "=========================================="
echo "Start time: \$(date '+%Y-%m-%d %H:%M:%S')"
dev="enp0s3"
gw="10.0.2.2"
dns1="10.144.53.53"
target="$target"
conn=\$(nmcli -t -f NAME,TYPE connection show --active | grep ethernet | head -n 1 | cut -d: -f1)
conn=\${conn:-"Wired Connection"}

echo "Device: \$dev"
echo "Connection: \$conn"
echo "Gateway IP: \$gw"
echo "DNS1 IP: \$dns1"
echo "Target domain: \$target"
ip a show dev "\$dev"
ip r
ip neigh show

echo -e "\\n=========================================="
echo "=== Step 1: Stable Baseline (5 Pings to Gateway) ==="
echo "=========================================="
base_ok=0
for i in 1 2 3 4 5; do
    t_start=\$(date +%s%N)
    if res=\$(ping -c 1 -W 1 "\$gw" 2>&1); then
        t_end=\$(date +%s%N)
        dur_ms=\$(( (t_end - t_start) / 1000000 ))
        rtt=\$(echo "\$res" | grep "rtt min" || echo "\$res" | grep -o "[0-9.]* ms" | tail -n 1)
        echo "Baseline Ping \$i to Gateway: SUCCESS in \${dur_ms}ms (\$rtt)"
        base_ok=\$((base_ok + 1))
    else
        echo "Baseline Ping \$i to Gateway: FAILED"
    fi
    sleep 0.5
done
echo "Baseline result: \$base_ok/5 succeeded"

echo -e "\\n=========================================="
echo "=== Step 2: Triggering Interface Link Carrier Drop (Down/Up) ==="
echo "=========================================="
echo "Executing: ip link set dev '\$dev' down at \$(date '+%Y-%m-%d %H:%M:%S.%3N')"
ip link set dev "\$dev" down
sleep 2

echo "Executing: ip link set dev '\$dev' up at \$(date '+%Y-%m-%d %H:%M:%S.%3N')"
t_up_start=\$(date +%s%N)
ip link set dev "\$dev" up

# Ensure NetworkManager reconnects the profile
nmcli connection up "\$conn" 2>&1 || true

t_up_end=\$(date +%s%N)
up_ms=\$(( (t_up_end - t_up_start) / 1000000 ))
echo "Link restored in \${up_ms}ms at \$(date '+%Y-%m-%d %H:%M:%S.%3N')"

echo -e "\\n=========================================="
echo "=== Step 3: Second-by-Second Gateway, DNS1 & Resolution Monitoring ==="
echo "=========================================="
timeout_detected=0
first_drop_sec=0
recovery_sec=0

for sec in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35; do
    t_p_start=\$(date +%s%N)
    res_gw=\$(ping -c 1 -W 1 "\$gw" 2>&1)
    rc_gw=\$?
    res_dns1=\$(ping -c 1 -W 1 "\$dns1" 2>&1)
    rc_dns1=\$?
    res_name=\$(getent hosts "\$target" 2>&1)
    rc_name=\$?
    t_p_end=\$(date +%s%N)
    from_up=\$(( (t_p_end - t_up_end) / 1000000 ))

    rtt_gw=\$(echo "\$res_gw" | grep -o "[0-9.]* ms" | tail -n 1)
    rtt_dns1=\$(echo "\$res_dns1" | grep -o "[0-9.]* ms" | tail -n 1)

    status_gw=\$([ \$rc_gw -eq 0 ] && echo "OK (\$rtt_gw)" || echo "DROP")
    status_dns1=\$([ \$rc_dns1 -eq 0 ] && echo "OK (\$rtt_dns1)" || echo "DROP")
    status_name=\$([ \$rc_name -eq 0 ] && echo "OK" || echo "FAIL")

    echo "Second \$sec (+\${from_up}ms): Gateway: \$status_gw | DNS1: \$status_dns1 | Resolve: \$status_name"

    if [ \$rc_gw -ne 0 ] || [ \$rc_dns1 -ne 0 ] || [ \$rc_name -ne 0 ]; then
        if [ "\$timeout_detected" -eq 0 ]; then
            timeout_detected=1
            first_drop_sec=\$sec
            echo "--> TIMEOUT / PACKET DROP DETECTED at Second \$sec (+\${from_up}ms)!"
        fi
    else
        if [ "\$timeout_detected" -eq 1 ] && [ "\$recovery_sec" -eq 0 ]; then
            recovery_sec=\$sec
            echo "--> FULL RECOVERY at Second \$sec (+\${from_up}ms)!"
            break
        fi
    fi
    sleep 0.5
done

echo -e "\\n=========================================="
echo "=== Step 4: Kernel Carrier & Driver Events ==="
echo "=========================================="
dmesg | grep -E "enp0s3|carrier|virtio_net|link" | tail -n 30
journalctl -u NetworkManager --no-pager | grep -E "carrier|state change|enp0s3" | tail -n 30

echo -e "\\n=========================================="
echo "=== SUMMARY OF LINK FLAP EXPERIMENT ==="
echo "Baseline (Before Link Drop): \$base_ok/5 success"
if [ "\$timeout_detected" -eq 1 ]; then
    blackout_dur=\$((recovery_sec - first_drop_sec))
    echo "30s Timeout / Drop:          CONFIRMED! Dropped at Second \$first_drop_sec, Recovered at Second \$recovery_sec"
    echo "Blackout Duration:           ~\${blackout_dur} seconds"
    exit 99
else
    echo "30s Timeout / Drop:          NOT DETECTED (All requests succeeded)"
    exit 0
fi
EOF

    write_sut_file('/tmp/normal_dns_test.sh', $script);
    my $ret = script_run('bash /tmp/normal_dns_test.sh', timeout => 120);
    script_run('rm -f /tmp/normal_dns_test.sh');

    $self->collect_and_upload_all_logs;

    if (defined $ret && $ret == 99) {
        die "Interface link down/up 30-second timeout CONFIRMED! Trace uploaded to kea_server_all_logs.log.";
    } else {
        die "Interface link down/up test completed: NO 30-second timeout occurred (ret=$ret). Trace uploaded to kea_server_all_logs.log.";
    }
}

sub collect_and_upload_all_logs {
    my ($self) = @_;
    select_serial_terminal;
    type_string("\cc\n");

    my $log_file = '/tmp/kea_server_all_logs.log';
    my $script = q{#!/bin/bash
log_file='/tmp/kea_server_all_logs.log'
{
    echo "=========================================="
    echo "=== Network & IP Configuration ==="
    echo "=========================================="
    ip a; echo; ip r; echo; ip neigh show

    echo -e "\n=========================================="
    echo "=== DNS & Resolver Status ==="
    echo "=========================================="
    ls -la /etc/resolv.conf; echo "--- /etc/resolv.conf ---"; cat /etc/resolv.conf
    echo "--- DNS test query ---"; getent hosts updates.suse.com 2>&1 || true

    echo -e "\n=========================================="
    echo "=== Base Snapshots resolv.conf (Test 1) ==="
    echo "=========================================="
    ls -la /.snapshots/*/snapshot/etc/resolv.conf 2>/dev/null
    head -n 20 /.snapshots/*/snapshot/etc/resolv.conf 2>/dev/null
    ls -la /.snapshots/*/snapshot/run 2>/dev/null

    echo -e "\n=========================================="
    echo "=== Nameserver Tests (Test 3) ==="
    echo "=========================================="
    for ns in $(awk '/nameserver/ {print $2}' /etc/resolv.conf); do
        echo "--- NS $ns ---"
        ping -c 1 -W 2 "$ns" 2>&1 || true
        host -W 2 updates.suse.com "$ns" 2>&1 || nslookup updates.suse.com "$ns" 2>&1 || true
    done

    echo -e "\n=========================================="
    echo "=== NetworkManager Journal ==="
    echo "=========================================="
    journalctl -u NetworkManager --no-pager

    echo -e "\n=========================================="
    echo "=== Transactional Update Log ==="
    echo "=========================================="
    cat /var/log/transactional-update.log 2>/dev/null

    echo -e "\n=========================================="
    echo "=== Zypper Log (Test 4) ==="
    echo "=========================================="
    ls -la /var/log/zypp/ 2>/dev/null
    tail -n 200 /var/log/zypp/zypper.log 2>/dev/null

    echo -e "\n=========================================="
    echo "=== System Journal Errors ==="
    echo "=========================================="
    journalctl -b -p err..emerg --no-pager

    echo -e "\n=========================================="
    echo "=== Dmesg (recent) ==="
    echo "=========================================="
    dmesg | tail -n 100
} >> "$log_file" 2>&1
};

    eval {
        write_sut_file('/tmp/collect_logs.sh', $script);
        script_run('bash /tmp/collect_logs.sh', timeout => 60);
        script_run('rm -f /tmp/collect_logs.sh');
    };

    upload_logs($log_file, failok => 1);
}

sub post_fail_hook {
    my ($self) = @_;
    $self->collect_and_upload_all_logs;
    $self->SUPER::post_fail_hook;
}

1;
