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
use utils qw(zypper_call systemctl);
use network_utils 'iface';
use serial_terminal 'select_serial_terminal';
use version_utils qw(is_sle is_tumbleweed package_version_cmp);
use package_utils 'install_package';

sub run {
    my ($self) = @_;
    select_serial_terminal;
    delete $bmwqemu::vars{_SKIP_POST_FAIL_HOOKS};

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

sub collect_and_upload_all_logs {
    my ($self) = @_;
    select_serial_terminal;
    type_string("\cc\n");

    my $log = '/tmp/kea_server_all_logs.log';
    script_run("echo '=== Log Collector Started ===' > $log");

    my @cmds = (
        "echo '=== Network & Host DNS ===' >> $log",
        "{ ip a; echo; ip r; echo; ip neigh; echo; ls -la /etc/resolv.conf; cat /etc/resolv.conf; } >> $log 2>&1",
        "echo '=== Snapshots resolv.conf (Test 1) ===' >> $log",
        "{ ls -la /.snapshots/*/snapshot/etc/resolv.conf; head -n 20 /.snapshots/*/snapshot/etc/resolv.conf; ls -la /.snapshots/*/snapshot/run; } >> $log 2>&1",
        "echo '=== Nameservers (Test 3) ===' >> $log",
"{ for ns in \$(awk '/nameserver/ {print \$2}' /etc/resolv.conf); do echo \"-- NS \$ns --\"; ping -c 1 -W 2 \$ns; host -W 2 updates.suse.com \$ns || nslookup updates.suse.com \$ns || true; done; getent hosts updates.suse.com; } >> $log 2>&1",
        "echo '=== Transactional Update Log ===' >> $log",
        "cat /var/log/transactional-update.log >> $log 2>&1",
        "echo '=== Zypper Logs (Test 4) ===' >> $log",
        "{ find /var/log /.snapshots -name 'zypper.log' -exec echo '== {} ==' \\; -exec tail -n 100 {} \\; ; } >> $log 2>&1",
        "echo '=== NetworkManager Journal ===' >> $log",
        "journalctl -u NetworkManager --no-pager >> $log 2>&1",
        "echo '=== System Errors ===' >> $log",
        "journalctl -b -p err..emerg --no-pager >> $log 2>&1",
        "echo '=== Dmesg (recent) ===' >> $log",
        "dmesg | tail -n 100 >> $log 2>&1",
    );

    for my $cmd (@cmds) {
        script_run($cmd, timeout => 20);
    }

    upload_logs($log, failok => 1);
}

sub post_fail_hook {
    my ($self) = @_;
    $self->collect_and_upload_all_logs;
    $self->SUPER::post_fail_hook;
}

1;
