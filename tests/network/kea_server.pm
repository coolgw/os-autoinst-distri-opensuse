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
use MIME::Base64 qw(encode_base64);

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

    my $log_file = '/tmp/kea_server_all_logs.log';
    my $collect_script = q{
log_file='/tmp/kea_server_all_logs.log'
{
    echo "=========================================="
    echo "=== Network & IP Configuration ==="
    echo "=========================================="
    ip a; echo; ip r; echo; ip neigh show; echo
    echo "--- Gateway Ping ---"
    ping -c 2 -W 2 10.0.2.2 2>&1 || true

    echo -e "\n=========================================="
    echo "=== Host DNS & Resolver Status ==="
    echo "=========================================="
    ls -la /etc/resolv.conf; echo "--- /etc/resolv.conf ---"; cat /etc/resolv.conf
    echo "--- Runtime resolve dirs ---"
    ls -la /run/systemd/resolve/ 2>/dev/null || true
    ls -la /run/NetworkManager/ 2>/dev/null || true

    echo -e "\n=========================================="
    echo "=== Base Snapshots resolv.conf & /run (Test 1) ==="
    echo "=========================================="
    echo "--- Snapper Snapshots ---"
    snapper list 2>/dev/null || true
    echo "--- Inspecting /.snapshots/*/snapshot/etc/resolv.conf ---"
    for snap in /.snapshots/*/snapshot; do
        if [ -d "$snap" ]; then
            echo "=== $snap ==="
            ls -la "$snap/etc/resolv.conf" 2>/dev/null || true
            if [ -f "$snap/etc/resolv.conf" ]; then
                echo "Content:"
                cat "$snap/etc/resolv.conf" 2>/dev/null || true
            fi
            echo "Check /run in snapshot:"
            ls -la "$snap/run" 2>/dev/null || true
        fi
    done

    echo -e "\n=========================================="
    echo "=== Tukit Mount Test (Test 2) ==="
    echo "=========================================="
    echo "--- Testing tukit open resolv.conf ---"
    snap_out=$(tukit --log=console open 2>&1 || true)
    echo "$snap_out"
    snap_id=$(echo "$snap_out" | awk '/ID:/ {print $2}')
    if [ -n "$snap_id" ]; then
        mount_dir=$(grep "transactional-update" /proc/mounts | tail -n 1 | awk '{print $2}')
        if [ -n "$mount_dir" ]; then
            echo "Active mount: $mount_dir"
            ls -la "$mount_dir/etc/resolv.conf" 2>/dev/null || true
            cat "$mount_dir/etc/resolv.conf" 2>/dev/null || true
            ls -la "$mount_dir/run" 2>/dev/null || true
        fi
        tukit --log=console abort "$snap_id" 2>&1 || true
    fi

    echo -e "\n=========================================="
    echo "=== Nameserver Reachability & Latency (Test 3) ==="
    echo "=========================================="
    for ns in $(awk '/nameserver/ {print $2}' /etc/resolv.conf); do
        echo "--- Testing nameserver $ns ---"
        ping -c 2 -W 2 $ns 2>&1 || true
        if command -v host >/dev/null 2>&1; then
            host -W 3 updates.suse.com $ns 2>&1 || true
        elif command -v nslookup >/dev/null 2>&1; then
            nslookup updates.suse.com $ns 2>&1 || true
        elif command -v dig >/dev/null 2>&1; then
            dig +time=3 +tries=1 @$ns updates.suse.com +short 2>&1 || true
        fi
    done
    echo "--- SUT getent queries ---"
    getent hosts updates.suse.com 2>&1 || true
    getent ahosts updates.suse.com 2>&1 || true

    echo -e "\n=========================================="
    echo "=== Transactional Update & Mounts ==="
    echo "=========================================="
    grep -E "transactional|snapshot|subvol" /proc/mounts 2>/dev/null || true
    cat /etc/transactional-update.conf 2>/dev/null || true
    cat /var/log/transactional-update.log 2>/dev/null || true

    echo -e "\n=========================================="
    echo "=== Zypper Logs Investigation (Test 4) ==="
    echo "=========================================="
    echo "--- Looking for zypper logs across /var/log and snapshots ---"
    find /var/log -name "*zypp*" -ls 2>/dev/null || true
    find /.snapshots -name "zypper.log" -ls 2>/dev/null || true
    if [ -f /var/log/zypp/zypper.log ]; then
        echo "--- /var/log/zypp/zypper.log (tail 150) ---"
        tail -n 150 /var/log/zypp/zypper.log 2>/dev/null || true
    fi
    for zlog in $(find /.snapshots -name "zypper.log" 2>/dev/null); do
        echo "--- $zlog (tail 150) ---"
        tail -n 150 "$zlog" 2>/dev/null || true
    done

    echo -e "\n=========================================="
    echo "=== NetworkManager Journal ==="
    echo "=========================================="
    journalctl -u NetworkManager --no-pager 2>/dev/null || true

    echo -e "\n=========================================="
    echo "=== Kea Services Journal & Logs ==="
    echo "=========================================="
    journalctl -u kea* -u kea-dhcp4* --no-pager 2>/dev/null || true
    cat /etc/kea/kea-dhcp4.conf /var/lib/kea/kea-leases4.csv /var/log/kea/kea.log 2>/dev/null || true

    echo -e "\n=========================================="
    echo "=== System Journal Errors ==="
    echo "=========================================="
    journalctl -b -p err..emerg --no-pager 2>/dev/null || true

    echo -e "\n=========================================="
    echo "=== Dmesg (recent) ==="
    echo "=========================================="
    dmesg | tail -n 100 2>/dev/null || true
} > "$log_file" 2>&1
};

    my $b64 = encode_base64($collect_script, '');
    script_run("echo '$b64' | base64 -d | bash", timeout => 120);
    upload_logs($log_file, failok => 1);
}

sub post_fail_hook {
    my ($self) = @_;
    $self->collect_and_upload_all_logs;
    $self->SUPER::post_fail_hook;
}

1;
