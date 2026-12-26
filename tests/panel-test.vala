// The Tailscale page against a stand-in for com.oculusdesktop.Tailscale1, the proxy pages against stand-in schemas,
// and the helpers that describe devices and connections

[DBus (name = "com.oculusdesktop.Tailscale1")]
public class FakeTailscale : Object {
    public string state { owned get; set; default = "Running"; }
    [DBus (name = "AuthURL")]
    public string auth_url { owned get; set; default = ""; }
    public string self_name { owned get; set; default = "laptop"; }
    [DBus (name = "SelfIP")]
    public string self_ip { owned get; set; default = "100.64.0.1"; }
    public string tailnet { owned get; set; default = "example.org.github"; }
    [DBus (name = "MagicDNS")]
    public bool magic_dns { get; set; default = true; }
    [DBus (name = "MagicDNSSuffix")]
    public string magic_dns_suffix { owned get; set; default = "tail.ts.net"; }
    public string exit_node { owned get; set; default = ""; }
    [DBus (name = "ExitNodeAllowLAN")]
    public bool exit_node_allow_lan { get; set; default = false; }
    public bool exit_node_paused { get; set; default = false; }
    [DBus (name = "SSH")]
    public bool ssh { get; set; default = false; }
    public string peers {
        owned get;
        set;
        default = "[{\"name\": \"desktop\", \"ip\": \"100.64.0.2\", \"os\": \"linux\", \"online\": true, " +
                  "\"direct\": true, \"relay\": \"\", \"exit_node_option\": true, \"exit_node\": false}," +
                  "{\"name\": \"phone\", \"ip\": \"100.64.0.3\", \"os\": \"\", \"online\": false, " +
                  "\"direct\": false, \"relay\": \"\", \"exit_node_option\": true, \"exit_node\": false}," +
                  "{\"name\": \"server\", \"ip\": \"100.64.0.4\", \"os\": \"linux\", \"online\": true, " +
                  "\"direct\": false, \"relay\": \"nyc\", \"exit_node_option\": false, \"exit_node\": false}]";
    }
    public string health { owned get; set; default = "[\"DNS is not working\"]"; }
    public string shares {
        owned get;
        set;
        default = "[{\"target\": \"/srv/photos\", \"url\": \"https://laptop.tail.ts.net/\", \"funnel\": true}]";
    }
    public string current_network { owned get; set; default = "Cafe"; }
    public string current_network_rule { owned get; set; default = "off"; }
    public string server { owned get; set; default = ""; }
    public bool managed { get; set; default = false; }

    // What the page asked for, in order
    private Mutex mutex = Mutex ();
    private string calls = "";

    [DBus (visible = false)]
    public string asked () {
        mutex.lock ();
        var copy = calls;
        mutex.unlock ();
        return copy;
    }

    private void record (string call) {
        mutex.lock ();
        calls += call + ";";
        mutex.unlock ();
    }

    [DBus (visible = false)]
    public void forget () {
        mutex.lock ();
        calls = "";
        mutex.unlock ();
    }

    public async void up () throws Error {
        record ("up");
    }

    public async void down () throws Error {
        record ("down");
    }

    public async void logout () throws Error {
        record ("logout");
    }

    [DBus (name = "SetAcceptDNS")]
    public async void change_accept_dns (bool enabled) throws Error {
        record ("dns " + enabled.to_string ());
    }

    [DBus (name = "SetSSH")]
    public async void change_ssh (bool enabled) throws Error {
        record ("ssh " + enabled.to_string ());
    }

    [DBus (name = "SetExitNodeAllowLAN")]
    public async void change_exit_node_allow_lan (bool enabled) throws Error {
        record ("lan " + enabled.to_string ());
    }

    [DBus (name = "SetExitNode")]
    public async void change_exit_node (string node) throws Error {
        record ("exit " + node);
    }

    public async void send_files (string device, string[] paths) throws Error {
    }

    public async void share_folder (string path, bool funnel) throws Error {
    }

    public async void stop_sharing () throws Error {
        record ("stop sharing");
        throw new IOError.FAILED ("Nothing is shared");
    }

    public async string netcheck () throws Error {
        return "  UDP: true\n";
    }

    public void set_network_rule (string network, string rule) throws Error {
        record ("rule " + network + "=" + rule);
    }
}

private static FakeTailscale fake;
private static DBusConnection fake_connection;
private static string home;

private delegate bool Condition ();

private static void wait_for (Condition condition, string what) {
    var deadline = get_monotonic_time () + 10 * TimeSpan.SECOND;
    while (!condition ()) {
        if (get_monotonic_time () > deadline) {
            error ("Timed out waiting for %s", what);
        }

        MainContext.default ().iteration (false);
    }
}

// On a thread of its own: the page calls one of the methods and waits for the answer
private static void start_fake_service () {
    var ready = new AsyncQueue<string> ();
    new Thread<void> ("tailscale", () => {
        var context = new MainContext ();
        context.push_thread_default ();
        try {
            fake_connection = Bus.get_sync (BusType.SESSION);
            fake_connection.register_object ("/com/oculusdesktop/Tailscale1", fake);
            fake_connection.call_sync (
                "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
                new Variant ("(su)", "com.oculusdesktop.tailscale", 0), null, DBusCallFlags.NONE, -1
            );
        } catch (Error e) {
            error ("%s", e.message);
        }

        ready.push ("ready");
        new MainLoop (context).run ();
    });
    ready.pop ();
}

// Tells the page that something changed, as the real service does
private static void changed (string name, Variant value) {
    var values = new VariantBuilder (new VariantType ("a{sv}"));
    values.add ("{sv}", name, value);
    try {
        fake_connection.emit_signal (
            null, "/com/oculusdesktop/Tailscale1", "org.freedesktop.DBus.Properties", "PropertiesChanged",
            new Variant ("(sa{sv}as)", "com.oculusdesktop.Tailscale1", values, null)
        );
    } catch (Error e) {
        error ("%s", e.message);
    }
}

private static void set_state (string state) {
    fake.state = state;
    changed ("State", new Variant.string (state));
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

private static Adw.PreferencesRow? find_row (Gtk.Widget root, string title) {
    var rows = all (root, typeof (Adw.PreferencesRow));
    for (int i = 0; i < rows.length; i++) {
        if (((Adw.PreferencesRow) rows[i]).title == title) {
            return (Adw.PreferencesRow) rows[i];
        }
    }

    return null;
}

private static Adw.PreferencesRow row (Gtk.Widget root, string title) {
    var found = find_row (root, title);
    if (found == null) {
        error ("No row called %s", title);
    }

    return found;
}

private static Gtk.Button button (Gtk.Widget root, string label) {
    var buttons = all (root, typeof (Gtk.Button));
    for (int i = 0; i < buttons.length; i++) {
        var found = (Gtk.Button) buttons[i];
        if (found.label == label || found.tooltip_text == label) {
            return found;
        }
    }

    error ("No button called %s", label);
}

// The page of the running case
private static Network.TailscalePage page;

private static Network.TailscalePage connected_page () {
    fake.state = "Running";
    fake.managed = false;
    fake.forget ();
    var page = new Network.TailscalePage ();
    wait_for (() => page.status == "Connected", "the page to connect");
    return page;
}

// Each Tailscale case starts with the service connected, nothing asked of it, and a page of its own
private static void set_up_tailscale (void* fixture) {
    page = connected_page ();
}

private static void tear_down_tailscale (void* fixture) {
    page = null;
    fake.managed = false;
    set_state ("Running");
    changed ("Managed", new Variant.boolean (false));
}

// Each proxy case starts and ends with the proxy settings as they were
private static void reset_proxy (void* fixture) {
    Network.Plug.proxy_settings.reset ("mode");
    Network.Plug.proxy_settings.reset ("ignore-hosts");
    var http = new GLib.Settings ("org.gnome.system.proxy.http");
    http.reset ("host");
    http.reset ("port");
    foreach (unowned var kind in new string[] { "https", "ftp", "socks" }) {
        var other = new GLib.Settings ("org.gnome.system.proxy." + kind);
        other.reset ("host");
        other.reset ("port");
    }
}

private static void shows_the_tailnet () {
    assert_true (page.status_switch.active);
    assert_cmpstr (page.tailnet_name, EQ, "example.org.github");
    assert_cmpstr (((Adw.ActionRow) row (page, "Tailnet")).subtitle, EQ, "example.org.github");
    assert_cmpstr (((Adw.ActionRow) row (page, "laptop")).subtitle, EQ, "100.64.0.1");
    assert_cmpstr (((Adw.ActionRow) row (page, "desktop")).subtitle, EQ, "100.64.0.2 · linux · Direct connection");
    assert_cmpstr (((Adw.ActionRow) row (page, "phone")).subtitle, EQ, "100.64.0.3 · Offline");
    assert_cmpstr (((Adw.ActionRow) row (page, "server")).subtitle, EQ, "100.64.0.4 · linux · Relayed");
    assert_false (button (row (page, "phone"), "Send Files…").sensitive);
    assert_nonnull (find_row (page, "DNS is not working"));
    assert_cmpstr (((Adw.ActionRow) row (page, "/srv/photos")).subtitle, EQ,
                   "https://laptop.tail.ts.net/ · Public on the internet");
    assert_cmpstr (((Adw.ActionRow) row (page, "Server")).subtitle, EQ, "Tailscale");

    var exits = (Adw.ComboRow) row (page, "Exit Node");
    assert_cmpuint (exits.model.get_n_items (), EQ, 3);
    assert_cmpstr (((Gtk.StringList) exits.model).get_string (2), EQ, "phone (offline)");
    var here = (Adw.ComboRow) row (page, "On This Network");
    assert_cmpstr (here.subtitle, EQ, "Cafe");
    assert_cmpuint (here.selected, EQ, 1);

    // Filling in the page is not the person changing anything
    assert_cmpstr (fake.asked (), EQ, "");
}

private static void changes_are_sent_to_the_service () {

    ((Adw.SwitchRow) row (page, "MagicDNS")).active = false;
    wait_for (() => fake.asked () == "dns false;", "MagicDNS");
    fake.forget ();
    ((Adw.SwitchRow) row (page, "Tailscale SSH")).active = true;
    wait_for (() => fake.asked () == "ssh true;", "SSH");
    fake.forget ();
    ((Adw.ComboRow) row (page, "Exit Node")).selected = 1;
    wait_for (() => fake.asked () == "exit 100.64.0.2;", "the exit node");
    fake.forget ();

    var here = (Adw.ComboRow) row (page, "On This Network");
    here.selected = 2;
    wait_for (() => fake.asked () == "rule Cafe=100.64.0.2;", "a rule naming a device");
    fake.forget ();
    here.selected = 0;
    wait_for (() => fake.asked () == "rule Cafe=;", "the rule to be cleared");
    fake.forget ();

    button (page, "Sign Out").clicked ();
    wait_for (() => fake.asked () == "logout;", "sign out");
    fake.forget ();
    page.status_switch.active = false;
    wait_for (() => fake.asked () == "down;", "disconnect");
}

private static void failures_and_checks_are_shown () {
    button (page, "Stop All").clicked ();
    wait_for (() => {
        var labels = all (page, typeof (Gtk.Label));
        for (int i = 0; i < labels.length; i++) {
            var label = (Gtk.Label) labels[i];
            if (label.has_css_class ("error") && label.visible && label.label.contains ("Nothing is shared")) {
                return true;
            }
        }

        return false;
    }, "the error");

    button (page, "Run Network Check").clicked ();
    wait_for (() => {
        var labels = all (page, typeof (Gtk.Label));
        for (int i = 0; i < labels.length; i++) {
            if (((Gtk.Label) labels[i]).label == "UDP: true") {
                return true;
            }
        }

        return false;
    }, "the network check");
}

private static void follows_the_state_of_the_service () {
    var stack = (Gtk.Stack) all (page, typeof (Gtk.Stack))[0];

    set_state ("NeedsLogin");
    wait_for (() => page.status == "Sign in required", "the sign-in state");
    assert_cmpstr (stack.visible_child_name, EQ, "login");
    button (page, "Sign In").clicked ();
    wait_for (() => fake.asked () == "up;", "sign in");

    set_state ("Starting");
    wait_for (() => page.status == "Connecting…", "connecting");
    assert_false (page.status_switch.sensitive);

    set_state ("Stopped");
    wait_for (() => page.status == "Disconnected", "disconnected");
    assert_false (page.status_switch.active);
    fake.forget ();
    page.status_switch.active = true;
    wait_for (() => fake.asked () == "up;", "reconnecting");

    set_state ("Unavailable");
    wait_for (() => page.status == "Not installed", "not installed");
    assert_cmpstr (stack.visible_child_name, EQ, "off");
    assert_false (page.status_switch.sensitive);

    set_state ("Disabled");
    wait_for (() => page.status == "Off", "off");
    assert_true (button (page, "Sign Out").sensitive);
}

private static void a_managed_account_cannot_change_it () {
    fake.managed = true;
    changed ("Managed", new Variant.boolean (true));
    wait_for (() => !button (page, "Sign Out").sensitive, "the controls to lock");
    assert_false (page.status_switch.sensitive);
    assert_false (((Adw.SwitchRow) row (page, "MagicDNS")).sensitive);
    assert_false (((Adw.SwitchRow) row (page, "Tailscale SSH")).sensitive);
    assert_false (((Adw.ComboRow) row (page, "Exit Node")).sensitive);
    assert_cmpstr (((Adw.ActionRow) row (page, "Server")).subtitle, EQ, "Managed by your parent");
}

private static void proxy_mode_shows_and_switches () {
    var settings = Network.Plug.proxy_settings;
    var page = new Network.Widgets.ProxyPage ();
    assert_cmpstr (page.status, EQ, "Disabled");

    // A mode set elsewhere is shown, not rewritten, whether the page is open or about to be
    settings.set_string ("mode", "manual");
    assert_cmpstr (settings.get_string ("mode"), EQ, "manual");
    assert_cmpstr (page.status, EQ, "Enabled (manual mode)");
    assert_true (page.status_switch.active);
    var opened = new Network.Widgets.ProxyPage ();
    assert_cmpstr (settings.get_string ("mode"), EQ, "manual");
    assert_true (opened.status_switch.active);
    settings.set_string ("mode", "none");
    assert_false (page.status_switch.active);

    settings.set_string ("mode", "auto");
    assert_cmpstr (page.status, EQ, "Enabled (auto mode)");
    assert_true (page.status_switch.active);
    settings.set_string ("mode", "manual");
    assert_cmpstr (page.status, EQ, "Enabled (manual mode)");
    page.status_switch.active = false;
    assert_cmpstr (settings.get_string ("mode"), EQ, "none");
    assert_cmpstr (page.status, EQ, "Disabled");
    page.status_switch.active = true;
    assert_cmpstr (settings.get_string ("mode"), EQ, "auto");
    assert_cmpstr (page.status, EQ, "Enabled (auto mode)");
}

private static void one_proxy_for_every_protocol () {
    var page = new Network.Widgets.ConfigurationPage ();
    var http = new GLib.Settings ("org.gnome.system.proxy.http");
    var socks = new GLib.Settings ("org.gnome.system.proxy.socks");
    var ftp = new GLib.Settings ("org.gnome.system.proxy.ftp");

    var checks = all (page, typeof (Gtk.CheckButton));
    Gtk.CheckButton? same = null;
    Gtk.CheckButton? manual = null;
    for (int i = 0; i < checks.length; i++) {
        var check = (Gtk.CheckButton) checks[i];
        if (check.label == "Use this proxy server for all protocols") {
            same = check;
        } else if (check.label == "Manual proxy configuration") {
            manual = check;
        }
    }

    // Everything is empty, so the same
    assert_true (same.active);
    manual.active = true;
    assert_cmpstr (Network.Plug.proxy_settings.get_string ("mode"), EQ, "manual");
    http.set_string ("host", "proxy.example");
    http.set_int ("port", 3128);
    assert_cmpstr (socks.get_string ("host"), EQ, "proxy.example");
    assert_cmpint (ftp.get_int ("port"), EQ, 3128);

    same.active = false;
    http.set_string ("host", "other.example");
    assert_cmpstr (socks.get_string ("host"), EQ, "proxy.example");
}

private static void proxy_exceptions_are_added_and_removed () {
    var page = new Network.Widgets.ExecepionsPage ();
    var entry = (Gtk.Entry) all (page, typeof (Gtk.Entry))[0];
    var add = button (page, "Add Exception");
    assert_false (add.sensitive);
    entry.text = " a.example , b.example,, ";
    add.clicked ();
    var settings = Network.Plug.proxy_settings;
    assert_cmpstr (string.joinv ("|", settings.get_strv ("ignore-hosts")), EQ, "localhost|a.example|b.example");
    assert_cmpstr (entry.text, EQ, "");

    var rows = all (page, typeof (Gtk.ListBoxRow));
    assert_cmpuint (rows.length, EQ, 3);
    button (rows[1], "Remove exception").clicked ();
    assert_cmpstr (string.joinv ("|", settings.get_strv ("ignore-hosts")), EQ, "localhost|b.example");
}

private static NM.Connection wifi (string mode, bool secured, string method) {
    var connection = NM.SimpleConnection.new ();
    var general = new NM.SettingConnection ();
    general.set_property (NM.SettingConnection.TYPE, "802-11-wireless");
    connection.add_setting (general);
    var wireless = new NM.SettingWireless ();
    wireless.set_property (NM.SettingWireless.MODE, mode);
    connection.add_setting (wireless);
    if (secured) {
        connection.add_setting (new NM.SettingWirelessSecurity ());
    }

    var ip4 = new NM.SettingIP4Config ();
    ip4.set_property (NM.SettingIPConfig.METHOD, method);
    connection.add_setting (ip4);
    return connection;
}

private static void hotspots_are_recognised () {
    assert_true (Network.Utils.get_connection_is_hotspot (wifi ("ap", true, "shared")));
    assert_true (Network.Utils.get_connection_is_hotspot (wifi ("adhoc", true, "shared")));
    assert_false (Network.Utils.get_connection_is_hotspot (wifi ("infrastructure", true, "shared")));
    assert_false (Network.Utils.get_connection_is_hotspot (wifi ("ap", false, "shared")));
    assert_false (Network.Utils.get_connection_is_hotspot (wifi ("ap", true, "auto")));

    var wired = NM.SimpleConnection.new ();
    var general = new NM.SettingConnection ();
    general.set_property (NM.SettingConnection.TYPE, "802-3-ethernet");
    wired.add_setting (general);
    assert_false (Network.Utils.get_connection_is_hotspot (wired));
}

private static void devices_are_described () {
    assert_cmpstr (Network.Utils.state_to_string (NM.DeviceState.ACTIVATED), EQ, "Connected");
    assert_cmpstr (Network.Utils.state_to_string (NM.DeviceState.NEED_AUTH), EQ, "Requires more information");
    assert_cmpstr (Network.Utils.state_to_string (NM.DeviceState.UNAVAILABLE), EQ, "Cable unplugged");
    assert_cmpstr (Network.Utils.state_to_string (NM.DeviceState.UNKNOWN), EQ, "Unknown");
    assert_cmpstr (Network.Utils.type_to_string (NM.DeviceType.WIFI), EQ, "Wi-Fi");
    assert_cmpstr (Network.Utils.type_to_string (NM.DeviceType.MODEM), EQ, "Modem");
    assert_cmpstr (Network.Utils.type_to_string (NM.DeviceType.UNKNOWN), EQ, "Unknown");
}

public static int main (string[] args) {
    try {
        home = DirUtils.make_tmp ("network-test-XXXXXX");
    } catch (Error e) {
        error ("%s", e.message);
    }

    // Before anything asks GLib for a user folder
    Environment.set_variable ("HOME", home, true);
    Environment.set_variable ("XDG_DATA_HOME", home + "/data", true);
    Environment.set_variable ("XDG_CONFIG_HOME", home + "/config", true);

    // A bus of the test's own: the page must never reach the Tailscale service of the machine running the test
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

    Test.init (ref args);
    // Theme and service warnings of a bare test session are not failures; criticals still are
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    Adw.init ();

    fake = new FakeTailscale ();
    start_fake_service ();
    Network.Plug.proxy_settings = new GLib.Settings ("org.gnome.system.proxy");

    var tailscale_suite = new TestSuite ("tailscale");
    tailscale_suite.add (new TestCase ("shows", set_up_tailscale,
        (fixture) => shows_the_tailnet (), tear_down_tailscale));
    tailscale_suite.add (new TestCase ("changes", set_up_tailscale,
        (fixture) => changes_are_sent_to_the_service (), tear_down_tailscale));
    tailscale_suite.add (new TestCase ("errors", set_up_tailscale,
        (fixture) => failures_and_checks_are_shown (), tear_down_tailscale));
    tailscale_suite.add (new TestCase ("states", set_up_tailscale,
        (fixture) => follows_the_state_of_the_service (), tear_down_tailscale));
    tailscale_suite.add (new TestCase ("managed", set_up_tailscale,
        (fixture) => a_managed_account_cannot_change_it (), tear_down_tailscale));
    TestSuite.get_root ().add_suite ((owned) tailscale_suite);
    // First, while no other proxy page is alive and watching the same settings
    var proxy_suite = new TestSuite ("proxy");
    proxy_suite.add (new TestCase ("all-protocols", reset_proxy,
        (fixture) => one_proxy_for_every_protocol (), reset_proxy));
    proxy_suite.add (new TestCase ("mode", reset_proxy, (fixture) => proxy_mode_shows_and_switches (), reset_proxy));
    proxy_suite.add (new TestCase ("exceptions", reset_proxy,
        (fixture) => proxy_exceptions_are_added_and_removed (), reset_proxy));
    TestSuite.get_root ().add_suite ((owned) proxy_suite);
    Test.add_func ("/utils/hotspot", hotspots_are_recognised);
    Test.add_func ("/utils/names", devices_are_described);
    var result = Test.run ();
    bus.stop ();
    return result;
}
