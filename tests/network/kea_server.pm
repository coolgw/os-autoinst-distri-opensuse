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
    select_serial_terminal;

    my $server_nic = iface();
    my $config = 'network_bonding/kea-dhcp4.conf';

    my $repo_host = is_sle ? 'updates.suse.com' : 'download.opensuse.org';
    record_info('net debug', script_output('ip a; echo; ip r; echo; cat /etc/resolv.conf', proceed_on_failure => 1));
    record_info('dns debug', script_output('resolvectl status 2>&1 || systemd-resolve --status 2>&1 || true', proceed_on_failure => 1));
    script_run("for i in \$(seq 1 5); do getent hosts $repo_host & done; wait", timeout => 30);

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
}

sub post_fail_hook {
    my ($self) = @_;
    select_serial_terminal;

    my $log_file = '/tmp/kea_server_all_logs.log';
    my $collector = <<'EOF';
log_file="/tmp/kea_server_all_logs.log"
{
    echo "=========================================="
    echo "=== Network & IP Configuration ==="
    echo "=========================================="
    ip a 2>&1
    echo
    ip r 2>&1
    echo -e "\n=========================================="
    echo "=== DNS & Resolver Status ==="
    echo "=========================================="
    ls -la /etc/resolv.conf 2>&1
    echo "--- /etc/resolv.conf ---"
    cat /etc/resolv.conf 2>&1
    echo "--- resolvectl status ---"
    resolvectl status 2>&1 || systemd-resolve --status 2>&1 || true
    echo "--- DNS test query ---"
    getent hosts updates.suse.com 2>&1 || true
    getent hosts download.opensuse.org 2>&1 || true
    echo -e "\n=========================================="
    echo "=== NetworkManager & systemd-resolved Journal ==="
    echo "=========================================="
    journalctl -u NetworkManager -u systemd-resolved --no-pager 2>&1
    echo -e "\n=========================================="
    echo "=== Transactional Update Log ==="
    echo "=========================================="
    cat /var/log/transactional-update.log 2>&1
    echo -e "\n=========================================="
    echo "=== Zypper Log ==="
    echo "=========================================="
    cat /var/log/zypp/zypper.log 2>&1
    echo -e "\n=========================================="
    echo "=== Kea Services Journal ==="
    echo "=========================================="
    journalctl -u kea* -u kea-dhcp4* --no-pager 2>&1
    echo -e "\n=========================================="
    echo "=== Kea Config & Lease Files ==="
    echo "=========================================="
    [ -f /etc/kea/kea-dhcp4.conf ] && cat /etc/kea/kea-dhcp4.conf 2>&1
    [ -f /var/lib/kea/kea-leases4.csv ] && cat /var/lib/kea/kea-leases4.csv 2>&1
    echo -e "\n=========================================="
    echo "=== Kea Log (/var/log/kea/kea.log) ==="
    echo "=========================================="
    cat /var/log/kea/kea.log 2>&1
    echo -e "\n=========================================="
    echo "=== System Journal Errors ==="
    echo "=========================================="
    journalctl -b -p err..emerg --no-pager 2>&1
    echo -e "\n=========================================="
    echo "=== Dmesg (recent) ==="
    echo "=========================================="
    dmesg 2>&1 | tail -n 100
} > "$log_file"
EOF
    script_run($_) foreach (split /\n/, $collector);
    upload_logs($log_file, failok => 1);

    $self->SUPER::post_fail_hook;
}

1;
