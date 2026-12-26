// The sidebar and the device, Wi-Fi, hotspot and VPN pages against a stand-in NetworkManager. The radios are a
// file, nm-connection-editor is a script which notes how it was run, and both buses are the test's own.

private const uint32 UNAVAILABLE = 20;
private const uint32 DISCONNECTED = 30;
private const uint32 PREPARE = 40;
private const uint32 ACTIVATED = 100;
private const uint32 FAILED = 120;

private const uint32 PSK = 0x100;
private const uint32 ENTERPRISE = 0x200;
private const uint32 SAE = 0x400;
private const uint32 OWE = 0x800;
private const uint32 WEP = 0x2;

private static FakeNetworkManager fake;
private static string home;
private static string radios;
private static Gtk.Window window;
private static Network.Plug plug;
private static Network.MainView view;

private static string wired;
private static string wired_profile;
private static string wireless;
private static string modem;
private static string home_ap;
private static string home_uuid;
private static string cafe_profile;
private static string hotspot_profile;
private static string openvpn_profile;
private static string wireguard_profile;

private delegate bool Condition ();

private static void wait_for (Condition condition, string what) {
    var deadline = get_monotonic_time () + 10 * TimeSpan.SECOND;
    while (!condition ()) {
        if (get_monotonic_time () > deadline) {
            error ("Timed out waiting for %s. Asked: %s", what, fake.asked ());
        }

        MainContext.default ().iteration (false);
    }
}

private static void settle (uint milliseconds = 200) {
    var done = false;
    Timeout.add (milliseconds, () => {
        done = true;
        return Source.REMOVE;
    });
    while (!done) {
        MainContext.default ().iteration (true);
    }
}

private static void wait_asked (string fragment) {
    wait_for (() => fragment in fake.asked (), fragment);
}

private static void collect (Gtk.Widget root, Type type, GenericArray<Gtk.Widget> into) {
    if (root.get_type ().is_a (type)) {
        into.add (root);
    }

    for (var child = root.get_first_child (); child != null; child = child.get_next_sibling ()) {
        collect (child, type, into);
    }
}

private static GenericArray<Gtk.Widget> all (Gtk.Widget root, Type type) {
    var found = new GenericArray<Gtk.Widget> ();
    collect (root, type, found);
    return found;
}

private static Gtk.Button? find_button (Gtk.Widget root, string label) {
    var buttons = all (root, typeof (Gtk.Button));
    for (int i = 0; i < buttons.length; i++) {
        var found = (Gtk.Button) buttons[i];
        if (found.label == label || found.tooltip_text == label) {
            return found;
        }
    }

    return null;
}

private static Gtk.Button button (Gtk.Widget root, string label) {
    var found = find_button (root, label);
    if (found == null) {
        error ("No button called %s", label);
    }

    return found;
}

private static bool has_text (Gtk.Widget root, string text) {
    var labels = all (root, typeof (Gtk.Label));
    for (int i = 0; i < labels.length; i++) {
        if (((Gtk.Label) labels[i]).label == text) {
            return true;
        }
    }

    return false;
}

private static Gtk.Window? find_window (Type type) {
    foreach (unowned var toplevel in Gtk.Window.list_toplevels ()) {
        if (toplevel.get_type ().is_a (type) && toplevel.visible) {
            return (Gtk.Window) toplevel;
        }
    }

    return null;
}

private static Gtk.Window wait_window (Type type) {
    wait_for (() => find_window (type) != null, "a window of " + type.name ());
    return find_window (type);
}

private static Granite.MessageDialog message (string primary) {
    Granite.MessageDialog? found = null;
    wait_for (() => {
        foreach (unowned var toplevel in Gtk.Window.list_toplevels ()) {
            var dialog = toplevel as Granite.MessageDialog;
            if (dialog != null && dialog.visible && dialog.primary_text == primary) {
                found = dialog;
            }
        }

        return found != null;
    }, "the dialog " + primary);
    return found;
}

private static Network.Widgets.Page[] pages_of (Type type) {
    Network.Widgets.Page[] found = {};
    var items = all (view, typeof (Network.Widgets.DeviceItem));
    for (int i = 0; i < items.length; i++) {
        var page = ((Network.Widgets.DeviceItem) items[i]).page;
        if (page.get_type ().is_a (type)) {
            found += page;
        }
    }

    return found;
}

private static Network.Widgets.Page page_of (Type type) {
    var found = pages_of (type);
    if (found.length != 1) {
        error ("%d pages of %s", found.length, type.name ());
    }

    return found[0];
}

private static Network.Widgets.DeviceItem item_of (Network.Widgets.Page page) {
    var items = all (view, typeof (Network.Widgets.DeviceItem));
    for (int i = 0; i < items.length; i++) {
        if (((Network.Widgets.DeviceItem) items[i]).page == page) {
            return (Network.Widgets.DeviceItem) items[i];
        }
    }

    error ("No item for %s", page.title);
}

private static Gtk.Widget? header_of (Type type) {
    var pages = pages_of (type);
    return pages.length > 0 ? item_of (pages[0]).get_header () : null;
}

private static Network.WifiMenuItem[] networks (Gtk.Widget root) {
    Network.WifiMenuItem[] found = {};
    var items = all (root, typeof (Network.WifiMenuItem));
    for (int i = 0; i < items.length; i++) {
        found += (Network.WifiMenuItem) items[i];
    }

    return found;
}

private static Network.WifiMenuItem? find_network (Gtk.Widget root, string name) {
    foreach (unowned var item in networks (root)) {
        if (item.ssid_label.label == name) {
            return item;
        }
    }

    return null;
}

private static string editor_runs () {
    string text;
    try {
        FileUtils.get_contents (home + "/editor.log", out text);
    } catch (FileError e) {
        // Not run yet
        return "";
    }

    return text;
}

// The requests to the radios written since the file was last cut back to its two devices: "type:soft"
private static string radio_requests () {
    uint8[] data;
    try {
        FileUtils.get_data (radios, out data);
    } catch (FileError e) {
        error ("%s", e.message);
    }

    var requests = "";
    for (int i = 16; i + 8 <= data.length; i += 8) {
        if (data[i + 5] == 3) {
            requests += "%u:%u;".printf (data[i + 4], data[i + 6]);
        }
    }

    return requests;
}

private static void forget_radio_requests () {
    assert_cmpint (Posix.truncate (radios, 16), EQ, 0);
}

private static uint8[] radio (uint8 index, uint8 type, uint8 operation, uint8 soft, uint8 hard) {
    return { index, 0, 0, 0, type, operation, soft, hard };
}

private static NM.Connection profile (string id, string type, out string uuid) {
    var connection = NM.SimpleConnection.new ();
    uuid = NM.Utils.uuid_generate ();
    var general = new NM.SettingConnection () {
        id = id,
        uuid = uuid,
        type = type
    };
    connection.add_setting (general);
    return connection;
}

private static NM.Connection wifi_profile (string id, string mode, string method) {
    string uuid;
    var connection = profile (id, "802-11-wireless", out uuid);
    var wifi = new NM.SettingWireless () {
        ssid = new Bytes (id.data),
        mode = mode
    };
    connection.add_setting (wifi);
    connection.add_setting (new NM.SettingWirelessSecurity () { key_mgmt = "wpa-psk" });
    connection.add_setting (new NM.SettingIP4Config () { method = method });
    return connection;
}

private static void build_network () {
    wired = fake.add_device ("test-eth0", 1, "Wired", ACTIVATED);
    fake.set_device (wired, "IpInterface", new Variant.string ("lo"));
    var wired_connection = profile ("Office", "802-3-ethernet", out home_uuid);
    wired_connection.add_setting (new NM.SettingWired ());
    wired_profile = fake.add_connection (wired_connection);
    fake.set_device (wired, "AvailableConnections", FakeNetworkManager.paths ({ wired_profile }));
    fake.set_device (wired, "Ip4Config", FakeNetworkManager.path (
        fake.add_ip4 ("192.0.2.10", 24, "192.0.2.1", { "192.0.2.53", "192.0.2.54" })
    ));
    fake.set_device (wired, "Ip6Config", FakeNetworkManager.path (fake.add_ip6 ("2001:db8::10", 64)));
    fake.add_active (wired_profile, "Office", home_uuid, "802-3-ethernet", 2, { wired });

    wireless = fake.add_device ("test-wlan0", 2, "Wireless", DISCONNECTED);
    home_ap = fake.add_access_point (wireless, "Home", 90, PSK);
    fake.add_access_point (wireless, "Cafe", 60, 0);
    fake.add_access_point (wireless, "Library", 40, OWE);
    fake.add_access_point (wireless, "Work", 20, PSK | ENTERPRISE);

    modem = fake.add_device ("test-wwan0", 8, "Modem", DISCONNECTED);
    fake.set_property_of (modem, FakeNetworkManager.NM + ".Device.Modem", "CurrentCapabilities",
                          new Variant.uint32 (8));

    // Never listed
    fake.add_device ("veth1", 1, "Wired", DISCONNECTED);

    var cafe = wifi_profile ("Cafe", "infrastructure", "auto");
    cafe.remove_setting (typeof (NM.SettingWirelessSecurity));
    cafe_profile = fake.add_connection (cafe);
    var hotspot = wifi_profile ("Spot", "ap", "shared");
    hotspot_profile = fake.add_connection (hotspot);
    fake.set_secrets (hotspot_profile, "802-11-wireless-security", "psk", "stored-secret");

    string uuid;
    var openvpn = profile ("Work VPN", "vpn", out uuid);
    var vpn = new NM.SettingVpn () {
        service_type = "org.freedesktop.NetworkManager.openvpn"
    };
    vpn.add_data_item ("remote", "vpn.example.org");
    vpn.add_data_item ("username", "sam");
    openvpn.add_setting (vpn);
    openvpn_profile = fake.add_connection (openvpn);

    var wireguard = profile ("Tunnel", "wireguard", out uuid);
    var tunnel = new NM.SettingWireGuard ();
    var peer = new NM.WireGuardPeer ();
    peer.set_public_key ("YWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXowMTIzNDU=", false);
    peer.set_endpoint ("wg.example.org:51820", false);
    tunnel.append_peer (peer);
    wireguard.add_setting (tunnel);
    wireguard_profile = fake.add_connection (wireguard);
}

private static void the_plug_can_be_found () {
    assert_cmpstr (plug.code_name, EQ, "com.oculusdesktop.settings.network");
    assert_true (plug.supported_settings.has_key ("network"));
    assert_true (plug.get_widget () == view);

    var done = false;
    plug.search.begin ("vpn", (obj, res) => {
        var results = plug.search.end (res);
        assert_true (results.has_key ("Network → VPN"));
        assert_true (results.has_key ("Network → Airplane Mode"));
        done = true;
    });
    wait_for (() => done, "the search");
}

private static void the_sidebar_lists_every_adapter () {
    wait_for (() => pages_of (typeof (Network.Widgets.Page)).length == 7, "the pages");
    assert_cmpstr (page_of (typeof (Network.Widgets.EtherInterface)).title, EQ, "Wired");
    assert_cmpstr (page_of (typeof (Network.WifiInterface)).title, EQ, "Wireless");
    assert_cmpstr (page_of (typeof (Network.Widgets.HotspotInterface)).title, EQ, "Hotspot");
    assert_cmpstr (page_of (typeof (Network.Widgets.ModemInterface)).title, EQ, "Mobile Broadband");
    wait_for (() => header_of (typeof (Network.VPNPage)) != null || header_of (typeof (Network.Widgets.ProxyPage)) != null
                    || header_of (typeof (Network.TailscalePage)) != null
                    || header_of (typeof (Network.Widgets.HotspotInterface)) != null, "the headings");
    var headings = "";
    foreach (unowned var page in pages_of (typeof (Network.Widgets.Page))) {
        var header = item_of (page).get_header () as Granite.HeaderLabel;
        if (header != null) {
            headings += header.label + ";";
        }
    }

    assert_true ("Devices;" in headings);
    assert_true ("Virtual;" in headings);

    var ethernet = item_of (page_of (typeof (Network.Widgets.EtherInterface)));
    assert_cmpstr (ethernet.subtitle, EQ, "Connected");
    // The connected adapter is the one opened
    var list = (Gtk.ListBox) ethernet.parent;
    wait_for (() => list.get_selected_row () == ethernet, "the wired adapter to be selected");

    var proxy = item_of (page_of (typeof (Network.Widgets.ProxyPage)));
    proxy.activate ();
    var stack = (Gtk.Stack) page_of (typeof (Network.Widgets.ProxyPage)).get_ancestor (typeof (Gtk.Stack));
    ethernet.activate ();
    assert_true (stack.visible_child != proxy.page);
}

private static void the_wired_page_shows_the_address () {
    var page = page_of (typeof (Network.Widgets.EtherInterface));
    assert_true (page.status_switch.active);
    assert_cmpstr (page.status, EQ, "Connected");
    foreach (unowned var text in new string[] {
        "192.0.2.10", "255.255.255.0", "192.0.2.1", "192.0.2.53, 192.0.2.54", "2001:db8::10/64"
    }) {
        assert_true (has_text (page, text));
    }

    // Traffic counters come from the kernel's figures for the interface
    page.update ();
    assert_false (has_text (page, "Unknown"));

    fake.forget ();
    button (page, "Advanced Settings…").clicked ();
    wait_for (() => "--edit=" + home_uuid in editor_runs (), "the editor");
}

private static void connection_switches_are_saved () {
    var page = page_of (typeof (Network.Widgets.EtherInterface));
    var switches = all (page, typeof (Network.Widgets.InfoBox));
    var box = (Network.Widgets.InfoBox) switches[0];
    var found = all (box, typeof (Gtk.Switch));
    var reduce = (Gtk.Switch) found[0];
    var auto = (Gtk.Switch) found[1];
    assert_true (auto.active);
    assert_false (reduce.active);

    fake.forget ();
    auto.active = false;
    wait_asked ("Update2 " + wired_profile);
    assert_true ("'autoconnect': <false>" in fake.asked ());

    fake.forget ();
    reduce.active = true;
    wait_asked ("Update2 " + wired_profile);
    assert_true ("'metered': <1>" in fake.asked ());

    fake.forget ();
    reduce.active = false;
    wait_asked ("Update2 " + wired_profile);
    assert_true ("'metered': <2>" in fake.asked ());

    // A change made elsewhere is shown
    var changed = profile ("Office", "802-3-ethernet", out home_uuid);
    changed.add_setting (new NM.SettingWired ());
    changed.get_setting_connection ().set_property (NM.SettingConnection.METERED, NM.Metered.GUESS_YES);
    fake.change_connection (wired_profile, changed);
    wait_for (() => reduce.active && auto.active, "the switches to follow");
}

private static void the_wired_switch_connects_and_disconnects () {
    var page = page_of (typeof (Network.Widgets.EtherInterface));

    fake.failing = "Disconnect";
    fake.forget ();
    page.status_switch.active = false;
    var dialog = message ("Failed To Disconnect");
    assert_true (page.status_switch.active);
    dialog.response (Gtk.ResponseType.CLOSE);

    fake.failing = "";
    fake.forget ();
    page.status_switch.active = false;
    wait_asked ("Disconnect " + wired);

    fake.set_state (wired, DISCONNECTED);
    wait_for (() => page.status == "Disconnected", "the page to disconnect");
    assert_false (page.status_switch.active);

    fake.forget ();
    page.status_switch.active = true;
    wait_asked ("ActivateConnection");
    assert_true (wired in fake.asked ());

    fake.set_state (wired, PREPARE);
    wait_for (() => page.status == "In preparation", "preparation");
    page.update ();
    assert_false (page.status_switch.sensitive);

    fake.set_state (wired, FAILED);
    wait_for (() => page.status == "Failed to connect", "the failure");
    page.update ();
    assert_false (page.status_switch.sensitive);
    assert_false (page.status_switch.active);

    fake.set_state (wired, UNAVAILABLE);
    wait_for (() => page.status == "Cable unplugged", "the cable to go");
    page.update ();
    assert_true (has_text (page, "This Wired Network is Unavailable"));

    fake.set_state (wired, ACTIVATED);
    wait_for (() => page.status == "Connected", "the page to reconnect");
}

// An adapter with nothing connected has no profile to change, and gets one when it connects
private static void the_switches_follow_the_profile_in_use () {
    var device = fake.add_device ("test-eth1", 1, "Wired", DISCONNECTED);
    wait_for (() => pages_of (typeof (Network.Widgets.EtherInterface)).length == 2, "the second adapter");
    Network.Widgets.Page? page = null;
    foreach (unowned var each in pages_of (typeof (Network.Widgets.EtherInterface))) {
        if (((NM.Object) each.device).get_path () == device) {
            page = each;
        }
    }

    var found = all (all (page, typeof (Network.Widgets.InfoBox))[0], typeof (Gtk.Switch));
    var reduce = (Gtk.Switch) found[0];
    var auto = (Gtk.Switch) found[1];
    assert_false (auto.sensitive);
    assert_false (reduce.sensitive);

    string uuid;
    var spare = profile ("Spare", "802-3-ethernet", out uuid);
    spare.add_setting (new NM.SettingWired ());
    spare.get_setting_connection ().set_property (NM.SettingConnection.AUTOCONNECT, false);
    var saved = fake.add_connection (spare);
    var active = fake.add_active (saved, "Spare", uuid, "802-3-ethernet", 2, { device });
    fake.set_state (device, ACTIVATED);
    wait_for (() => auto.sensitive && reduce.sensitive, "the switches to be usable");
    assert_false (auto.active);

    fake.forget ();
    auto.active = true;
    wait_asked ("Update2 " + saved);

    fake.remove_active (active, { device });
    fake.set_state (device, DISCONNECTED);
    wait_for (() => !auto.sensitive, "the switches to be unusable");
    fake.remove_device (device);
    fake.remove_connection (saved);
    wait_for (() => pages_of (typeof (Network.Widgets.EtherInterface)).length == 1, "it to go");
}

private static void adapters_come_and_go () {
    var second = fake.add_device ("usb0", 1, "Wired", DISCONNECTED);
    wait_for (() => pages_of (typeof (Network.Widgets.EtherInterface)).length == 2, "the second adapter");
    var pages = pages_of (typeof (Network.Widgets.EtherInterface));
    // With two of them, each is named after its device
    assert_cmpstr (pages[0].title, EQ, pages[0].device.get_description ());
    assert_cmpstr (pages[1].title, EQ, pages[1].device.get_description ());

    // Removing the adapter which is on screen opens another
    var added = ((NM.Object) pages[0].device).get_path () == second ? pages[0] : pages[1];
    var list = (Gtk.ListBox) item_of (added).parent;
    list.select_row (item_of (added));
    fake.remove_device (second);
    wait_for (() => pages_of (typeof (Network.Widgets.EtherInterface)).length == 1, "it to go");
    assert_nonnull (list.get_selected_row ());
    assert_cmpstr (page_of (typeof (Network.Widgets.EtherInterface)).title, EQ, "Wired");
}

private static void the_modem_is_named_after_its_kind () {
    var page = page_of (typeof (Network.Widgets.ModemInterface));
    assert_cmpstr (page.status, EQ, "Disconnected");
    assert_false (page.status_switch.active);

    page.update_name (2);
    assert_cmpstr (page.title, EQ, "Mobile Broadband: " + page.device.get_description ());
    fake.set_property_of (modem, FakeNetworkManager.NM + ".Device.Modem", "CurrentCapabilities",
                          new Variant.uint32 (1));
    wait_for (() => {
        page.update_name (1);
        return page.title == "Modem";
    }, "the telephone modem");
    page.update_name (2);
    assert_cmpstr (page.title, EQ, "Modem: " + page.device.get_description ());

    button (page, "Edit Connections…").clicked ();
    wait_for (() => "run \n" in editor_runs (), "the editor");
}

private static void nearby_networks_are_listed () {
    var page = page_of (typeof (Network.WifiInterface));
    wait_for (() => networks (page).length == 4, "the access points");
    string[] names = {};
    foreach (unowned var item in networks (page)) {
        names += item.ssid_label.label;
    }

    // Strongest first
    assert_cmpstr (string.joinv (",", names), EQ, "Home,Cafe,Library,Work");

    var home_network = find_network (page, "Home");
    assert_true (home_network.is_secured);
    assert_cmpstr (home_network.status_label.label, EQ, "<span font_size='small'>WPA encrypted</span>");
    assert_cmpstr (home_network.img_strength.icon_name, EQ, "network-wireless-signal-excellent");
    assert_false (find_network (page, "Cafe").is_secured);
    assert_cmpstr (find_network (page, "Cafe").img_strength.icon_name, EQ, "network-wireless-signal-good");
    assert_cmpstr (find_network (page, "Library").status_label.label, EQ,
                   "<span font_size='small'>Passwordless encrypted</span>");
    assert_cmpstr (find_network (page, "Library").img_strength.icon_name, EQ, "network-wireless-signal-ok");
    assert_cmpstr (find_network (page, "Work").img_strength.icon_name, EQ, "network-wireless-signal-weak");

    var sae = fake.add_access_point (wireless, "Fresh", 10, SAE);
    var wep = fake.add_access_point (wireless, "Old", 9, WEP);
    wait_for (() => find_network (page, "Old") != null && find_network (page, "Fresh") != null, "two more");
    assert_cmpstr (find_network (page, "Fresh").status_label.label, EQ,
                   "<span font_size='small'>WPA3 encrypted</span>");
    assert_true (find_network (page, "Old").is_secured);

    // A second access point of the same network adds no row, and the row lasts until both are gone
    var second = fake.add_access_point (wireless, "Fresh", 85, SAE);
    wait_for (() => find_network (page, "Fresh").img_strength.icon_name.has_suffix ("excellent"), "the stronger");
    assert_cmpint (networks (page).length, EQ, 6);
    fake.remove_access_point (wireless, second);
    wait_for (() => find_network (page, "Fresh").img_strength.icon_name.has_suffix ("weak"), "the weaker");
    fake.remove_access_point (wireless, sae);
    fake.remove_access_point (wireless, wep);
    wait_for (() => networks (page).length == 4, "them to go");
}

private static void connect_to (Network.Widgets.Page page, string name) {
    fake.forget ();
    button (find_network (page, name), "Connect").clicked ();
}

// libnma's own dialog asks GTK 4 for an icon size from GTK 3, which is not this panel's to fix, so criticals are not
// failures while one is being built
private static Gtk.Dialog password_dialog (Gtk.Button opener) {
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR);
    opener.clicked ();
    var dialog = (Gtk.Dialog) wait_window (typeof (NMA.WifiDialog));
    settle ();
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    return dialog;
}

private static void joining_a_network () {
    var page = page_of (typeof (Network.WifiInterface));
    // One with a saved profile is simply activated
    connect_to (page, "Cafe");
    wait_asked ("ActivateConnection");
    assert_false ("AddAndActivate" in fake.asked ());
    assert_true (cafe_profile in fake.asked ());

    // Without one, a passwordless encrypted network is added
    connect_to (page, "Library");
    wait_asked ("AddAndActivateConnection");
    assert_true ("'key-mgmt': <'owe'>" in fake.asked ());

    // A password is asked for first
    fake.forget ();
    var join_home = button (find_network (page, "Home"), "Connect");
    var dialog = password_dialog (join_home);
    assert_false ("AddAndActivate" in fake.asked ());
    dialog.response (Gtk.ResponseType.CANCEL);
    settle ();
    assert_false ("AddAndActivate" in fake.asked ());

    password_dialog (join_home).response (Gtk.ResponseType.OK);
    wait_asked ("AddAndActivateConnection");
    assert_true ("'ssid': <[byte 0x48, 0x6f, 0x6d, 0x65]>" in fake.asked ());

    fake.forget ();
    password_dialog (button (find_network (page, "Work"), "Connect")).response (Gtk.ResponseType.OK);
    wait_asked ("AddAndActivateConnection");
    assert_true ("802-1x" in fake.asked ());

    fake.forget ();
    var hidden = button (page, "Connect to Hidden Network…");
    password_dialog (hidden).response (Gtk.ResponseType.CANCEL);
    password_dialog (hidden).response (Gtk.ResponseType.OK);
    wait_asked ("AddAndActivateConnection");
}

private static void the_connected_network_is_set_apart () {
    var page = page_of (typeof (Network.WifiInterface));
    var listed = find_network (page, "Home");
    var active = fake.add_active (cafe_profile, "Home", "0c0c0c0c-0000-4000-8000-000000000001",
                                  "802-11-wireless", 2, { wireless });
    fake.set_property_of (wireless, FakeNetworkManager.NM + ".Device.Wireless", "ActiveAccessPoint",
                          FakeNetworkManager.path (home_ap));
    fake.set_state (wireless, ACTIVATED);
    wait_for (() => page.status == "Home", "the page to name the network");
    wait_for (() => !listed.visible, "the row to leave the list");
    wait_for (() => find_button (page, "Disconnect") != null, "the connected row");

    button (page, "Settings…").clicked ();
    var dialog = (Granite.MessageDialog) wait_window (typeof (Granite.MessageDialog));
    assert_cmpstr (dialog.primary_text, EQ, "Home");
    var before = editor_runs ();
    dialog.response (0);
    wait_for (() => editor_runs () != before, "the editor");
    assert_false (dialog.visible);

    fake.forget ();
    button (page, "Disconnect").clicked ();
    wait_asked ("Disconnect " + wireless);

    fake.set_property_of (wireless, FakeNetworkManager.NM + ".Device.Wireless", "ActiveAccessPoint",
                          FakeNetworkManager.path ("/"));
    fake.remove_active (active, { wireless });
    fake.set_state (wireless, DISCONNECTED);
    wait_for (() => listed.visible && page.status == "Disconnected", "the row to come back");
    assert_null (find_button (page, "Disconnect"));
    // Reconnecting after a disconnect looks for networks again
    fake.set_state (wireless, PREPARE);
    wait_for (() => page.status == "In preparation", "preparation");
    fake.set_state (wireless, DISCONNECTED);
    wait_for (() => page.status == "Disconnected", "it to stop");

    fake.set_state (wireless, UNAVAILABLE);
    wait_for (() => page.status == "Disabled", "the radio to be off");
    page.update ();
    assert_false (button (page, "Connect to Hidden Network…").sensitive);
    fake.set_state (wireless, DISCONNECTED);
    wait_for (() => page.status == "Disconnected", "the radio to be back");
}

private static void the_hotspot_needs_a_password () {
    var page = page_of (typeof (Network.Widgets.HotspotInterface));
    var entries = all (page, typeof (Granite.ValidatedEntry));
    var key = (Granite.ValidatedEntry) entries[0];
    assert_false (page.status_switch.sensitive);

    key.text = "short";
    assert_false (page.status_switch.sensitive);
    assert_cmpstr (key.secondary_icon_tooltip_text, EQ, "Password needs to be at least 8 characters long");
    key.text = "long-enough";
    assert_true (page.status_switch.sensitive);

    fake.forget ();
    page.status_switch.active = true;
    wait_asked ("AddAndActivateConnection");
    var asked = fake.asked ();
    assert_true ("'mode': <'ap'>" in asked);
    assert_true ("'method': <'shared'>" in asked);
    assert_true ("'psk': <'long-enough'>" in asked);
    assert_true (wireless in asked);
}

private static void a_saved_hotspot_fills_in_its_password () {
    var page = page_of (typeof (Network.Widgets.HotspotInterface));
    var combos = all (page, typeof (Gtk.ComboBox));
    var combo = (Gtk.ComboBox) combos[0];
    var entries = all (page, typeof (Granite.ValidatedEntry));
    var key = (Granite.ValidatedEntry) entries[0];

    fake.forget ();
    combo.active = 1;
    wait_for (() => key.text == "stored-secret", "the saved password");
    wait_asked ("GetSecrets " + hotspot_profile);
    assert_false (key.sensitive);

    page.status_switch.active = false;
    fake.forget ();
    page.status_switch.active = true;
    wait_asked ("ActivateConnection");
    assert_true (hotspot_profile in fake.asked ());

    var active = fake.add_active (hotspot_profile, "Spot", "0c0c0c0c-0000-4000-8000-000000000002",
                                  "802-11-wireless", 2, { wireless });
    // As NetworkManager does, the adapter's own network is its active access point
    var own = fake.add_access_point (wireless, "Spot", 100, PSK);
    fake.set_property_of (wireless, FakeNetworkManager.NM + ".Device.Wireless", "ActiveAccessPoint",
                          FakeNetworkManager.path (own));
    fake.set_state (wireless, ACTIVATED);
    wait_for (() => page.status == "Connected", "the hotspot to start");
    assert_true (page.status_switch.active);
    assert_true (button (page, "Hotspot Settings…").sensitive);
    var wifi = page_of (typeof (Network.WifiInterface));
    wifi.update ();
    assert_cmpint (wifi.state, EQ, NM.DeviceState.DISCONNECTED);

    fake.forget ();
    page.status_switch.active = false;
    wait_asked ("DeactivateConnection");
    assert_true (active in fake.asked ());

    fake.set_property_of (wireless, FakeNetworkManager.NM + ".Device.Wireless", "ActiveAccessPoint",
                          FakeNetworkManager.path ("/"));
    fake.remove_access_point (wireless, own);
    fake.remove_active (active, { wireless });
    fake.set_state (wireless, DISCONNECTED);
    wait_for (() => page.status == "Disconnected", "the hotspot to stop");
    combo.active = 0;
    assert_true (key.sensitive);

    page.update_name (2);
    assert_cmpstr (page.title, EQ, "Hotspot " + page.device.get_description ());
}

private static void airplane_mode_locks_the_radios () {
    var page = page_of (typeof (Network.WifiInterface));
    var buttons = all (view, typeof (Granite.SwitchModelButton));
    var airplane = (Granite.SwitchModelButton) buttons[0];
    assert_true (airplane.sensitive);
    assert_false (airplane.active);
    assert_true (page.status_switch.active);

    forget_radio_requests ();
    fake.forget ();
    page.status_switch.active = false;
    assert_cmpstr (radio_requests (), EQ, "1:1;");
    wait_asked ("Set " + FakeNetworkManager.ROOT);
    assert_true ("'WirelessEnabled', <false>" in fake.asked ());

    forget_radio_requests ();
    airplane.active = true;
    // Wi-Fi, ultra-wideband, WiMAX and mobile; not Bluetooth
    assert_cmpstr (radio_requests (), EQ, "1:1;3:1;4:1;5:1;");
}

private static Network.VPNMenuItem vpn_row (Network.Widgets.Page page, string name) {
    var rows = all (page, typeof (Network.VPNMenuItem));
    for (int i = 0; i < rows.length; i++) {
        var row = (Network.VPNMenuItem) rows[i];
        if (row.connection.get_id () == name) {
            return row;
        }
    }

    error ("No VPN called %s", name);
}

private static void vpns_connect_and_disconnect () {
    var page = page_of (typeof (Network.VPNPage));
    var work = vpn_row (page, "Work VPN");
    var tunnel = vpn_row (page, "Tunnel");

    fake.forget ();
    button (work, "Connect").clicked ();
    ((Gtk.ListBox) work.parent).row_activated (work);
    wait_asked ("ActivateConnection");
    assert_true (openvpn_profile in fake.asked ());

    var active = fake.add_active (openvpn_profile, "Work VPN", work.connection.get_uuid (), "vpn", 1, {});
    wait_for (() => work.state == NM.DeviceState.PREPARE, "the VPN to start");
    assert_cmpstr (page.status, EQ, "In preparation");
    fake.set_vpn_state (active, 7);
    fake.set_active_state (active, 4);
    wait_for (() => work.state == NM.DeviceState.DISCONNECTED || work.state == NM.DeviceState.FAILED
                    || work.state == NM.DeviceState.ACTIVATED, "it to move on");
    fake.set_vpn_state (active, 5);
    wait_for (() => work.state == NM.DeviceState.ACTIVATED, "the VPN to connect");
    assert_cmpstr (page.status, EQ, "Connected");

    fake.forget ();
    ((Gtk.ListBox) work.parent).row_activated (work);
    wait_asked ("DeactivateConnection");
    assert_true (active in fake.asked ());

    // An active connection cannot be forgotten
    fake.forget ();
    button (work, "Forget connection").clicked ();
    var refusal = message ("Failed to remove VPN connection");
    refusal.response (Gtk.ResponseType.CLOSE);
    assert_true (work.visible);

    fake.set_vpn_state (active, 6);
    wait_for (() => work.state == NM.DeviceState.FAILED, "the VPN to fail");
    fake.remove_active (active, {});
    wait_for (() => fake != null && page.status != "Connected", "the VPN to end");

    var wg = fake.add_active (wireguard_profile, "Tunnel", tunnel.connection.get_uuid (), "wireguard", 1, {});
    // The page starts listening once it knows of the connection; NetworkManager reports each step after that
    settle ();
    fake.set_active_state (wg, 1);
    wait_for (() => tunnel.state == NM.DeviceState.PREPARE, "the tunnel to start");
    fake.set_active_state (wg, 2);
    wait_for (() => tunnel.state == NM.DeviceState.ACTIVATED, "the tunnel to connect");
    fake.set_active_state (wg, 3);
    wait_for (() => tunnel.state == NM.DeviceState.DISCONNECTED, "the tunnel to close");
    fake.remove_active (wg, {});

    // One that is already up when it appears has no step left to report
    wg = fake.add_active (wireguard_profile, "Tunnel", tunnel.connection.get_uuid (), "wireguard", 2, {});
    wait_for (() => tunnel.state == NM.DeviceState.ACTIVATED, "the row of a tunnel that is already up");
    fake.set_active_state (wg, 3);
    wait_for (() => tunnel.state == NM.DeviceState.DISCONNECTED, "the tunnel to close again");
    fake.remove_active (wg, {});
}

private static void vpn_details_are_shown () {
    var page = page_of (typeof (Network.VPNPage));
    button (vpn_row (page, "Work VPN"), "Connection info").clicked ();
    var dialog = (Network.Widgets.VPNInfoDialog) wait_window (typeof (Network.Widgets.VPNInfoDialog));
    assert_cmpstr (dialog.primary_text, EQ, "Work VPN");
    assert_true (has_text (dialog, "openvpn"));
    assert_true (has_text (dialog, "vpn.example.org"));
    assert_true (has_text (dialog, "sam"));
    var uuid = dialog.connection.get_uuid ();
    dialog.response (1);
    wait_for (() => "--edit=" + uuid in editor_runs (), "the editor");

    button (vpn_row (page, "Tunnel"), "Connection info").clicked ();
    dialog = (Network.Widgets.VPNInfoDialog) wait_window (typeof (Network.Widgets.VPNInfoDialog));
    assert_true (has_text (dialog, "wireguard"));
    assert_true (has_text (dialog, "wg.example.org:51820"));
    dialog.response (Gtk.ResponseType.CLOSE);
    wait_for (() => find_window (typeof (Network.Widgets.VPNInfoDialog)) == null, "the dialog to close");
}

private static void adding_a_vpn_opens_the_editor () {
    var page = page_of (typeof (Network.VPNPage));
    var buttons = all (page, typeof (Gtk.Button));
    Gtk.Button? add = null;
    for (int i = 0; i < buttons.length; i++) {
        if (has_text (buttons[i], "Add Connection…")) {
            add = (Gtk.Button) buttons[i];
        }
    }

    add.clicked ();
    wait_for (() => "--create --type=vpn" in editor_runs (), "the editor");

    var path = Environment.get_variable ("PATH");
    Environment.set_variable ("PATH", home + "/empty", true);
    add.clicked ();
    var failure = message ("Failed to run Connection Editor");
    failure.response (Gtk.ResponseType.CLOSE);
    Environment.set_variable ("PATH", path, true);
}

private static void a_forgotten_vpn_can_be_brought_back () {
    var page = page_of (typeof (Network.VPNPage));
    var toasts = all (page, typeof (Granite.Toast));
    var toast = (Granite.Toast) toasts[0];
    var work = vpn_row (page, "Work VPN");

    fake.forget ();
    button (work, "Forget connection").clicked ();
    assert_false (work.visible);
    toast.default_action ();
    assert_true (work.visible);
    settle (4000);
    assert_false ("Delete" in fake.asked ());

    button (work, "Forget connection").clicked ();
    wait_asked ("Delete " + openvpn_profile);

    fake.remove_connection (openvpn_profile);
    wait_for (() => all (page, typeof (Network.VPNMenuItem)).length == 1, "the row to go");
}

private static void radios_are_followed () {
    var fifo = home + "/radios.fifo";
    assert_cmpint (Posix.mkfifo (fifo, 0600), EQ, 0);
    var previous = RFKillManager.device_path;
    RFKillManager.device_path = fifo;
    var manager = new RFKillManager ();
    manager.open ();
    RFKillManager.device_path = previous;
    assert_false (manager.airplane_mode_available);
    assert_false (manager.airplane_mode);

    var writer = Posix.open (fifo, Posix.O_WRONLY);
    var added = 0;
    var changed = 0;
    var deleted = 0;
    manager.device_added.connect (() => added++);
    manager.device_changed.connect (() => changed++);
    manager.device_deleted.connect (() => deleted++);

    var bluetooth = radio (1, 2, 0, 0, 1);
    Posix.write (writer, bluetooth, 8);
    wait_for (() => added == 1, "Bluetooth");
    assert_false (manager.airplane_mode_available);

    var wlan = radio (0, 1, 0, 0, 0);
    Posix.write (writer, wlan, 8);
    wait_for (() => added == 2, "Wi-Fi");
    assert_true (manager.airplane_mode_available);
    assert_false (manager.airplane_mode);

    var locked = radio (0, 1, 2, 0, 1);
    Posix.write (writer, locked, 8);
    wait_for (() => changed == 1, "the hardware switch");
    assert_true (manager.airplane_mode);

    var removed = radio (0, 1, 1, 0, 0);
    Posix.write (writer, removed, 8);
    wait_for (() => deleted == 1, "the radio to go");
    assert_false (manager.airplane_mode_available);
    assert_cmpuint (manager.get_devices ().length (), EQ, 1);
    Posix.close (writer);

    // Leaving Airplane Mode also frees a Bluetooth radio which a hardware key locked. The requests go to the
    // file the manager reads, so give it one of its own
    var file = home + "/radios.one";
    try {
        FileUtils.set_data (file, bluetooth);
    } catch (FileError e) {
        error ("%s", e.message);
    }

    RFKillManager.device_path = file;
    var other = new RFKillManager ();
    other.open ();
    RFKillManager.device_path = previous;
    other.airplane_mode = false;
    uint8[] data;
    try {
        FileUtils.get_data (file, out data);
    } catch (FileError e) {
        error ("%s", e.message);
    }

    assert_cmpint (data.length, EQ, 8 * 6);
    assert_cmpint (data[8 * 5 + 4], EQ, 2);
    assert_cmpint (data[8 * 5 + 6], EQ, 0);
}

private static void turning_networking_off_disables_the_list () {
    var list = (Gtk.ListBox) item_of (page_of (typeof (Network.VPNPage))).parent;
    fake.set_property_of (FakeNetworkManager.ROOT, FakeNetworkManager.NM, "NetworkingEnabled",
                          new Variant.boolean (false));
    wait_for (() => !list.sensitive, "the list to be disabled");
    fake.set_property_of (FakeNetworkManager.ROOT, FakeNetworkManager.NM, "NetworkingEnabled",
                          new Variant.boolean (true));
    wait_for (() => list.sensitive && list.get_selected_row () != null, "the list to come back");
}

// A widget held weakly, to tell whether it was freed
private class Watched {
    public WeakRef held;
    public string name;

    public Watched (Object object) {
        held = WeakRef (object);
        name = object.get_type ().name ();
    }
}

// A view nobody holds any more is freed with its pages, which is what disconnects them from NetworkManager
private static void a_destroyed_view_stops_listening () {
    // It opens its first adapter while it is still outside any window, which GTK reports as a critical
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR);
    var another = new Network.MainView ();
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);

    var holder = new Gtk.Window () { child = another };
    holder.present ();

    // Connected to a network, the Wi-Fi page has a row and a dialog of its own for it
    var active = fake.add_active (cafe_profile, "Home", "0c0c0c0c-0000-4000-8000-000000000003",
                                  "802-11-wireless", 2, { wireless });
    fake.set_property_of (wireless, FakeNetworkManager.NM + ".Device.Wireless", "ActiveAccessPoint",
                          FakeNetworkManager.path (home_ap));
    fake.set_state (wireless, ACTIVATED);
    wait_for (() => find_button (another, "Disconnect") != null, "the connected row");

    var watched = new GenericArray<Watched> ();
    watched.add (new Watched (another));
    var items = all (another, typeof (Network.Widgets.DeviceItem));
    for (int i = 0; i < items.length; i++) {
        watched.add (new Watched (((Network.Widgets.DeviceItem) items[i]).page));
    }

    foreach (unowned var type in new Type[] { typeof (Network.Widgets.InfoBox), typeof (Network.VPNMenuItem),
                                              typeof (Network.WifiMenuItem) }) {
        var widgets = all (another, type);
        for (int i = 0; i < widgets.length; i++) {
            watched.add (new Watched (widgets[i]));
        }
    }

    items = null;
    another = null;
    holder.destroy ();
    holder = null;

    // A scan for networks which is under way holds its page for a few seconds
    var deadline = get_monotonic_time () + 10 * TimeSpan.SECOND;
    var left = "";
    do {
        MainContext.default ().iteration (false);
        left = "";
        for (uint i = 0; i < watched.length; i++) {
            if (watched[i].held.get () != null) {
                left += watched[i].name + " ";
            }
        }
    } while (left != "" && get_monotonic_time () < deadline);

    assert_cmpstr (left, EQ, "");

    fake.set_property_of (wireless, FakeNetworkManager.NM + ".Device.Wireless", "ActiveAccessPoint",
                          FakeNetworkManager.path ("/"));
    fake.remove_active (active, { wireless });
    fake.set_state (wireless, DISCONNECTED);
}

public static int main (string[] args) {
    try {
        home = DirUtils.make_tmp ("network-devices-XXXXXX");
    } catch (Error e) {
        error ("%s", e.message);
    }

    // Before anything asks GLib for a user folder
    Environment.set_variable ("HOME", home, true);
    Environment.set_variable ("XDG_DATA_HOME", home + "/data", true);
    Environment.set_variable ("XDG_CONFIG_HOME", home + "/config", true);

    DirUtils.create (home + "/bin", 0700);
    DirUtils.create (home + "/empty", 0700);
    radios = home + "/radios";
    try {
        FileUtils.set_contents (home + "/bin/nm-connection-editor",
                                "#!/bin/sh\necho \"run $*\" >> '%s/editor.log'\n".printf (home));
        var both = new ByteArray ();
        both.append (radio (0, 1, 0, 0, 0));
        both.append (radio (1, 2, 0, 0, 0));
        FileUtils.set_data (radios, both.data);
    } catch (FileError e) {
        error ("%s", e.message);
    }

    FileUtils.chmod (home + "/bin/nm-connection-editor", 0700);
    Environment.set_variable ("PATH", home + "/bin:" + Environment.get_variable ("PATH"), true);
    RFKillManager.device_path = radios;

    if (Environment.find_program_in_path ("dbus-daemon") == null) {
        return 77;
    }

    // Starting the bus unsets DISPLAY, which GTK still needs to reach Xvfb
    var display = Environment.get_variable ("DISPLAY");
    var bus = new TestDBus (TestDBusFlags.NONE);
    bus.up ();
    if (display != null) {
        Environment.set_variable ("DISPLAY", display, true);
    }

    if (!Gtk.init_check ()) {
        bus.stop ();
        return 77;
    }

    // libnm talks to the system bus: here that is the test's own, with the stand-in on it
    Environment.set_variable ("DBUS_SYSTEM_BUS_ADDRESS", bus.get_bus_address (), true);

    Adw.init ();

    try {
        fake = new FakeNetworkManager ();
    } catch (Error e) {
        error ("%s", e.message);
    }

    build_network ();
    Network.Plug.proxy_settings = new GLib.Settings ("org.gnome.system.proxy");

    var application = new Gtk.Application ("com.oculusdesktop.settings.network.Test", ApplicationFlags.NON_UNIQUE);
    try {
        application.register ();
    } catch (Error e) {
        error ("%s", e.message);
    }

    GLib.Application.set_default (application);
    plug = new Network.Plug ();
    view = (Network.MainView) plug.get_widget ();
    window = new Gtk.ApplicationWindow (application) {
        child = view,
        default_width = 900,
        default_height = 700
    };
    window.present ();
    settle (500);
    // Only now: the view opens its first adapter while it is still being built, outside any window, which GTK
    // reports as a critical. From here on criticals are failures; theme and service warnings of a bare session are not
    Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);

    Test.add_func ("/panel/plug/found", the_plug_can_be_found);
    Test.add_func ("/panel/sidebar/adapters", the_sidebar_lists_every_adapter);
    Test.add_func ("/panel/wired/address", the_wired_page_shows_the_address);
    Test.add_func ("/panel/wired/settings", connection_switches_are_saved);
    Test.add_func ("/panel/wired/switch", the_wired_switch_connects_and_disconnects);
    Test.add_func ("/panel/wired/profile", the_switches_follow_the_profile_in_use);
    Test.add_func ("/panel/sidebar/hotplug", adapters_come_and_go);
    Test.add_func ("/panel/modem/names", the_modem_is_named_after_its_kind);
    Test.add_func ("/panel/wifi/list", nearby_networks_are_listed);
    Test.add_func ("/panel/wifi/join", joining_a_network);
    Test.add_func ("/panel/wifi/connected", the_connected_network_is_set_apart);
    Test.add_func ("/panel/hotspot/new", the_hotspot_needs_a_password);
    Test.add_func ("/panel/hotspot/saved", a_saved_hotspot_fills_in_its_password);
    Test.add_func ("/panel/radios/switches", airplane_mode_locks_the_radios);
    Test.add_func ("/panel/radios/events", radios_are_followed);
    Test.add_func ("/panel/vpn/connect", vpns_connect_and_disconnect);
    Test.add_func ("/panel/vpn/details", vpn_details_are_shown);
    Test.add_func ("/panel/vpn/add", adding_a_vpn_opens_the_editor);
    Test.add_func ("/panel/vpn/forget", a_forgotten_vpn_can_be_brought_back);
    Test.add_func ("/panel/sidebar/networking", turning_networking_off_disables_the_list);
    Test.add_func ("/panel/leaks/destroyed", a_destroyed_view_stops_listening);
    var result = Test.run ();
    // libnm is still connected: losing the bus under it must neither end the program nor count as a failure
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR);
    try {
        Bus.get_sync (BusType.SYSTEM).exit_on_close = false;
    } catch (IOError e) {
        error ("%s", e.message);
    }

    bus.stop ();
    return result;
}
