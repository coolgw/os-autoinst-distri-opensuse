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

    $self->run_dns_benchmark;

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

sub run_dns_benchmark {
    my ($self) = @_;
    my $script = q{#!/bin/bash
log="/tmp/kea_server_all_logs.log"
echo "==========================================" >> "$log"
echo "=== DNS Transition & Zypper Simulation Benchmark ===" >> "$log"
echo "==========================================" >> "$log"

conn=$(nmcli -t -f NAME,TYPE connection show --active | grep ethernet | head -n 1 | cut -d: -f1)
conn=${conn:-"Wired Connection"}
target="updates.suse.com"

{
echo "Connection profile: $conn"
echo "Target domain: $target"
echo "Baseline test before disconnect:"
getent hosts "$target"

echo -e "\n--------------------------------------------------"
echo "RUN 1: Normal Single DNS Request after Reconnect"
echo "--------------------------------------------------"
nmcli connection down "$conn"
t_up_start=$(date +%s%N)
nmcli connection up "$conn"
t_up_end=$(date +%s%N)
up_ms=$(( (t_up_end - t_up_start) / 1000000 ))
echo "Network reconnected in ${up_ms}ms"

echo "Immediately sending sequential normal DNS requests:"
for attempt in 1 2 3 4 5 6 7 8 9 10; do
    t_start=$(date +%s%N)
    if res=$(getent hosts "$target" 2>&1); then
        t_end=$(date +%s%N)
        dur=$(( (t_end - t_start) / 1000000 ))
        total=$(( (t_end - t_up_end) / 1000000 ))
        echo "Normal Attempt $attempt: SUCCESS in ${dur}ms (total from connect: ${total}ms) -> $res"
        break
    else
        t_end=$(date +%s%N)
        dur=$(( (t_end - t_start) / 1000000 ))
        total=$(( (t_end - t_up_end) / 1000000 ))
        echo "Normal Attempt $attempt: FAILED in ${dur}ms (total from connect: ${total}ms)"
        sleep 1
    fi
done

echo -e "\n--------------------------------------------------"
echo "RUN 2: Simulating Zypper 5 Parallel Requests after Reconnect"
echo "--------------------------------------------------"
nmcli connection down "$conn"
t_up_start=$(date +%s%N)
nmcli connection up "$conn"
t_up_end=$(date +%s%N)
up_ms=$(( (t_up_end - t_up_start) / 1000000 ))
echo "Network reconnected in ${up_ms}ms"

echo "Immediately launching 5 parallel DNS requests (simulating Zypper preloader):"
rm -f /tmp/zypper_sim_*.log
pids=""
for w in 1 2 3 4 5; do
    (
        w_start=$(date +%s%N)
        if w_res=$(getent hosts "$target" 2>&1); then
            w_end=$(date +%s%N)
            w_dur=$(( (w_end - w_start) / 1000000 ))
            w_tot=$(( (w_end - t_up_end) / 1000000 ))
            echo "Zypper Worker $w: SUCCESS in ${w_dur}ms (total from connect: ${w_tot}ms) -> $w_res" > /tmp/zypper_sim_$w.log
        else
            w_end=$(date +%s%N)
            w_dur=$(( (w_end - w_start) / 1000000 ))
            w_tot=$(( (w_end - t_up_end) / 1000000 ))
            echo "Zypper Worker $w: FAILED in ${w_dur}ms (total from connect: ${w_tot}ms)" > /tmp/zypper_sim_$w.log
        fi
    ) &
    pids="$pids $!"
done
wait $pids
cat /tmp/zypper_sim_*.log
rm -f /tmp/zypper_sim_*.log

echo -e "\n=== Benchmark Finished at $(date '+%Y-%m-%d %H:%M:%S') ==="
} >> "$log" 2>&1
};

    write_sut_file('/tmp/dns_benchmark.sh', $script);
    script_run('bash /tmp/dns_benchmark.sh', timeout => 90);
    script_run('rm -f /tmp/dns_benchmark.sh');
}

sub collect_and_upload_all_logs {
    my ($self) = @_;
    select_serial_terminal;
    type_string("\cc\n");

    my $log_file = '/tmp/kea_server_all_logs.log';
    my $collect_cmd = "log_file='$log_file'; "
      . '{ echo "=========================================="; '
      . 'echo "=== Network & IP Configuration ==="; '
      . 'echo "=========================================="; '
      . 'ip a; echo; ip r; echo; ip neigh show; '
      . 'echo -e "\n=========================================="; '
      . 'echo "=== DNS & Resolver Status ==="; '
      . 'echo "=========================================="; '
      . 'ls -la /etc/resolv.conf; echo "--- /etc/resolv.conf ---"; cat /etc/resolv.conf; '
      . 'echo "--- DNS test query ---"; getent hosts updates.suse.com 2>&1 || true; '
      . 'echo -e "\n=========================================="; '
      . 'echo "=== Base Snapshots resolv.conf (Test 1) ==="; '
      . 'echo "=========================================="; '
      . 'ls -la /.snapshots/*/snapshot/etc/resolv.conf 2>/dev/null; '
      . 'head -n 20 /.snapshots/*/snapshot/etc/resolv.conf 2>/dev/null; '
      . 'ls -la /.snapshots/*/snapshot/run 2>/dev/null; '
      . 'echo -e "\n=========================================="; '
      . 'echo "=== Nameserver Tests (Test 3) ==="; '
      . 'echo "=========================================="; '
      . 'for ns in $(awk "/nameserver/ {print \$2}" /etc/resolv.conf); do echo "--- NS \$ns ---"; ping -c 1 -W 2 \$ns 2>&1 || true; host -W 2 updates.suse.com \$ns 2>&1 || nslookup updates.suse.com \$ns 2>&1 || true; done; '
      . 'echo -e "\n=========================================="; '
      . 'echo "=== NetworkManager Journal ==="; '
      . 'echo "=========================================="; '
      . 'journalctl -u NetworkManager --no-pager; '
      . 'echo -e "\n=========================================="; '
      . 'echo "=== Transactional Update Log ==="; '
      . 'echo "=========================================="; '
      . 'cat /var/log/transactional-update.log 2>/dev/null; '
      . 'echo -e "\n=========================================="; '
      . 'echo "=== Zypper Log (Test 4) ==="; '
      . 'echo "=========================================="; '
      . 'ls -la /var/log/zypp/ 2>/dev/null; '
      . 'tail -n 200 /var/log/zypp/zypper.log 2>/dev/null; '
      . 'echo -e "\n=========================================="; '
      . 'echo "=== System Journal Errors ==="; '
      . 'echo "=========================================="; '
      . 'journalctl -b -p err..emerg --no-pager; '
      . 'echo -e "\n=========================================="; '
      . 'echo "=== Dmesg (recent) ==="; '
      . 'echo "=========================================="; '
      . 'dmesg | tail -n 100; '
      . "} > \$log_file 2>&1";

    script_run($collect_cmd, timeout => 60);
    upload_logs($log_file, failok => 1);
}

sub post_fail_hook {
    my ($self) = @_;
    $self->collect_and_upload_all_logs;
    $self->SUPER::post_fail_hook;
}

1;
