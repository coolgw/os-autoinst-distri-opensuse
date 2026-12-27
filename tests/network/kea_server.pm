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
    my $script = <<"EOF";
#!/bin/bash
log="/tmp/kea_server_all_logs.log"
exec >> "\$log" 2>&1

echo "=========================================="
echo "=== Gateway vs External DNS Reachability & Hop Trace ==="
echo "=========================================="
echo "Start time: \$(date '+%Y-%m-%d %H:%M:%S')"
gw="10.0.2.2"
dns1="10.144.53.53"
dns2="10.144.53.54"

ip r
ip neigh show
ip -s link show dev enp0s3

timeout_detected=0
timeout_query_dur=0
recovery_dur=0

# Test consecutive pings to Gateway vs Primary DNS vs Secondary DNS
for i in 1 2 3 4 5 6 7 8 9 10; do
    echo "--- Round \$i ---"
    res_gw=\$(ping -c 1 -W 1 "\$gw" 2>&1)
    rc_gw=\$?
    rtt_gw=\$(echo "\$res_gw" | grep "rtt min" || echo "\$res_gw" | grep -o "[0-9.]* ms" | tail -n 1)

    res_dns2=\$(ping -c 1 -W 1 "\$dns2" 2>&1)
    rc_dns2=\$?
    rtt_dns2=\$(echo "\$res_dns2" | grep "rtt min" || echo "\$res_dns2" | grep -o "[0-9.]* ms" | tail -n 1)

    t_start=\$(date +%s%N)
    res_dns1=\$(ping -c 1 -W 2 "\$dns1" 2>&1)
    rc_dns1=\$?
    t_end=\$(date +%s%N)
    dur_ms=\$(( (t_end - t_start) / 1000000 ))
    rtt_dns1=\$(echo "\$res_dns1" | grep "rtt min" || echo "\$res_dns1" | grep -o "[0-9.]* ms" | tail -n 1)

    echo "Gateway (\$gw): \$([ \$rc_gw -eq 0 ] && echo "SUCCESS (\$rtt_gw)" || echo "FAILED")"
    echo "DNS2 (\$dns2):    \$([ \$rc_dns2 -eq 0 ] && echo "SUCCESS (\$rtt_dns2)" || echo "FAILED")"
    echo "DNS1 (\$dns1):    \$([ \$rc_dns1 -eq 0 ] && echo "SUCCESS in \${dur_ms}ms (\$rtt_dns1)" || echo "FAILED in \${dur_ms}ms")"

    if [ \$rc_dns1 -ne 0 ] || [ "\$dur_ms" -ge 2000 ]; then
        timeout_detected=1
        timeout_query_dur=\$dur_ms
        echo "--> Packet drop / timeout detected on DNS1 (\$dns1) on Round \$i!"
        echo "Interface packet drop statistics:"
        ip -s link show dev enp0s3
        echo "Hop tracing to \$dns1:"
        if command -v tracepath >/dev/null 2>&1; then
            tracepath -n -m 5 "\$dns1" 2>&1 || true
        elif command -v traceroute >/dev/null 2>&1; then
            traceroute -n -m 5 -w 1 "\$dns1" 2>&1 || true
        fi
        break
    fi
    sleep 1
done

if [ "\$timeout_detected" -eq 1 ]; then
    echo -e "\\n=== PACKET LOSS ON DNS1! Measuring recovery time and comparing Gateway / DNS2... ==="
    t_rec_start=\$(date +%s%N)
    recovered=0
    for r in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
        p_gw=\$(ping -c 1 -W 1 "\$gw" >/dev/null 2>&1 && echo "UP" || echo "DOWN")
        p_dns2=\$(ping -c 1 -W 1 "\$dns2" >/dev/null 2>&1 && echo "UP" || echo "DOWN")
        t_poll_start=\$(date +%s%N)
        if rec_res=\$(ping -c 1 -W 2 "\$dns1" 2>&1); then
            t_poll_end=\$(date +%s%N)
            poll_dur=\$(( (t_poll_end - t_poll_start) / 1000000 ))
            t_rec_end=\$(date +%s%N)
            recovery_dur=\$(( (t_rec_end - t_rec_start) / 1000000 ))
            echo "Recovery attempt \$r: DNS1 SUCCESS in \${poll_dur}ms [Gateway: \$p_gw, DNS2: \$p_dns2] (recovery duration: \${recovery_dur}ms)"
            recovered=1
            break
        else
            echo "Recovery attempt \$r: DNS1 STILL FAILING [Gateway: \$p_gw, DNS2: \$p_dns2]"
        fi
        sleep 1
    done

    echo "=========================================="
    echo "=== SUMMARY OF REACHABILITY ISOLATION ==="
    echo "DNS1 Timeout Duration:  \${timeout_query_dur}ms"
    if [ "\$recovered" -eq 1 ]; then
        echo "DNS1 Recovery Duration: \${recovery_dur}ms"
    else
        echo "DNS1 Recovery Duration: FAILED TO RECOVER within 30s"
    fi
    echo "=========================================="
    exit 99
fi

echo "All 10 reachability rounds completed without timeout."
exit 0
EOF

    write_sut_file('/tmp/normal_dns_test.sh', $script);
    my $ret = script_run('bash /tmp/normal_dns_test.sh', timeout => 120);
    script_run('rm -f /tmp/normal_dns_test.sh');

    if (defined $ret && $ret == 99) {
        die "Packet loss detected for 10.144.53.53! Aborting test to collect all traces.";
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
