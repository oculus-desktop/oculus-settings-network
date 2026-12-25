// A stand-in for NetworkManager on the test's own bus. libnm only needs the object tree (ObjectManager) and the
// few methods the panel calls, so every message is answered by a filter and no introspection is registered.

public class FakeNetworkManager : Object {
    public const string NM = "org.freedesktop.NetworkManager";
    public const string ROOT = "/org/freedesktop/NetworkManager";
    public const string SETTINGS = ROOT + "/Settings";

    // object path → interface → property → value
    private HashTable<string, HashTable<string, HashTable<string, Variant>>> objects =
        new HashTable<string, HashTable<string, HashTable<string, Variant>>> (str_hash, str_equal);
    private HashTable<string, Variant> settings = new HashTable<string, Variant> (str_hash, str_equal);
    private HashTable<string, Variant> secrets = new HashTable<string, Variant> (str_hash, str_equal);
    private RecMutex mutex = RecMutex ();
    private string calls = "";
    private DBusConnection connection;
    private int counter = 0;

    // Method names which answer with an error
    public string failing = "";

    public FakeNetworkManager () throws Error {
        connection = new DBusConnection.for_address_sync (
            Environment.get_variable ("DBUS_SYSTEM_BUS_ADDRESS"),
            DBusConnectionFlags.AUTHENTICATION_CLIENT | DBusConnectionFlags.MESSAGE_BUS_CONNECTION
        );

        put (ROOT, NM, "Version", new Variant.string ("1.58.0"));
        put (ROOT, NM, "State", new Variant.uint32 (70));
        put (ROOT, NM, "Connectivity", new Variant.uint32 (4));
        put (ROOT, NM, "NetworkingEnabled", new Variant.boolean (true));
        put (ROOT, NM, "WirelessEnabled", new Variant.boolean (true));
        put (ROOT, NM, "WirelessHardwareEnabled", new Variant.boolean (true));
        put (ROOT, NM, "Devices", paths ({}));
        put (ROOT, NM, "AllDevices", paths ({}));
        put (ROOT, NM, "ActiveConnections", paths ({}));
        put (SETTINGS, NM + ".Settings", "Connections", paths ({}));
        put (SETTINGS, NM + ".Settings", "CanModify", new Variant.boolean (true));

        // What a request to activate answers with. libnm waits for these to exist; they are listed nowhere
        var placeholder = global::NM.SimpleConnection.new ();
        var general = new global::NM.SettingConnection () {
            id = "Placeholder",
            uuid = global::NM.Utils.uuid_generate (),
            type = "802-3-ethernet"
        };
        placeholder.add_setting (general);
        placeholder.add_setting (new global::NM.SettingWired ());
        settings[SETTINGS + "/0"] = serialise (placeholder);
        put (SETTINGS + "/0", NM + ".Settings.Connection", "Unsaved", new Variant.boolean (false));
        put (ROOT + "/ActiveConnection/0", NM + ".Connection.Active", "Connection", path (SETTINGS + "/0"));
        put (ROOT + "/ActiveConnection/0", NM + ".Connection.Active", "Type", new Variant.string ("802-3-ethernet"));

        connection.add_filter (filter);
        // Granite's dialogs look up the account's colour preference, so that service has a stand-in too
        foreach (unowned var name in new string[] { NM, "org.freedesktop.Accounts" }) {
            connection.call_sync (
                "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
                new Variant ("(su)", name, 0), null, DBusCallFlags.NONE, -1
            );
        }
    }

    public static Variant paths (string[] list) {
        var builder = new VariantBuilder (new VariantType ("ao"));
        foreach (unowned var path in list) {
            builder.add ("o", path);
        }

        return builder.end ();
    }

    public static Variant path (string value) {
        return new Variant.object_path (value);
    }

    public static Variant bytes (string value) {
        var builder = new VariantBuilder (new VariantType ("ay"));
        foreach (var each in value.data) {
            builder.add ("y", each);
        }

        return builder.end ();
    }

    public string asked () {
        mutex.lock ();
        var copy = calls;
        mutex.unlock ();
        return copy;
    }

    public void forget () {
        mutex.lock ();
        calls = "";
        mutex.unlock ();
    }

    private void put (string object, string iface, string name, Variant value) {
        var interfaces = objects[object];
        if (interfaces == null) {
            interfaces = new HashTable<string, HashTable<string, Variant>> (str_hash, str_equal);
            objects[object] = interfaces;
        }

        var properties = interfaces[iface];
        if (properties == null) {
            properties = new HashTable<string, Variant> (str_hash, str_equal);
            interfaces[iface] = properties;
        }

        properties[name] = value;
    }

    private static Variant dictionary (HashTable<string, Variant> properties) {
        var builder = new VariantBuilder (new VariantType ("a{sv}"));
        properties.foreach ((name, value) => builder.add ("{sv}", name, value));
        return builder.end ();
    }

    private Variant interfaces_of (string object) {
        var builder = new VariantBuilder (new VariantType ("a{sa{sv}}"));
        objects[object].foreach ((iface, properties) => {
            builder.add ("{s@a{sv}}", iface, dictionary (properties));
        });
        return builder.end ();
    }

    private void emit (string object, string iface, string name, Variant arguments) {
        try {
            connection.emit_signal (null, object, iface, name, arguments);
        } catch (Error e) {
            error ("%s", e.message);
        }
    }

    public void set_property_of (string object, string iface, string name, Variant value) {
        mutex.lock ();
        put (object, iface, name, value);
        var builder = new VariantBuilder (new VariantType ("a{sv}"));
        builder.add ("{sv}", name, value);
        emit (object, "org.freedesktop.DBus.Properties", "PropertiesChanged",
              new Variant ("(s@a{sv}@as)", iface, builder.end (), new Variant.strv ({})));
        mutex.unlock ();
    }

    private void appear (string object) {
        emit ("/org/freedesktop", "org.freedesktop.DBus.ObjectManager", "InterfacesAdded",
              new Variant ("(o@a{sa{sv}})", object, interfaces_of (object)));
    }

    private void vanish (string object) {
        string[] names = {};
        objects[object].foreach ((iface) => names += iface);
        objects.remove (object);
        emit ("/org/freedesktop", "org.freedesktop.DBus.ObjectManager", "InterfacesRemoved",
              new Variant ("(o@as)", object, new Variant.strv (names)));
    }

    private void list (string object, string iface, string name, string item, bool present) {
        string[] result = {};
        var current = objects[object][iface][name];
        for (int i = 0; i < current.n_children (); i++) {
            var existing = current.get_child_value (i).get_string ();
            if (existing != item) {
                result += existing;
            }
        }

        if (present) {
            result += item;
        }

        set_property_of (object, iface, name, paths (result));
    }

    private string next (string kind) {
        return "%s/%s/%d".printf (ROOT, kind, ++counter);
    }

    // kind is the last part of the interface of the device type: Wired, Wireless or Modem
    public string add_device (string name, uint32 type, string kind, uint32 state) {
        mutex.lock ();
        var object = next ("Devices");
        put (object, NM + ".Device", "Interface", new Variant.string (name));
        put (object, NM + ".Device", "IpInterface", new Variant.string (name));
        put (object, NM + ".Device", "DeviceType", new Variant.uint32 (type));
        put (object, NM + ".Device", "State", new Variant.uint32 (state));
        put (object, NM + ".Device", "StateReason", new Variant ("(uu)", state, 0));
        put (object, NM + ".Device", "Managed", new Variant.boolean (true));
        // NetworkManager supports it, and can tell when its carrier goes
        put (object, NM + ".Device", "Capabilities", new Variant.uint32 (3));
        put (object, NM + ".Device", "AvailableConnections", paths ({}));
        put (object, NM + ".Device", "ActiveConnection", path ("/"));
        put (object, NM + ".Device", "Ip4Config", path ("/"));
        put (object, NM + ".Device", "Ip6Config", path ("/"));
        put (object, NM + ".Device." + kind, "HwAddress", new Variant.string ("02:00:00:00:00:%02X".printf (counter)));
        if (kind == "Wireless") {
            put (object, NM + ".Device.Wireless", "AccessPoints", paths ({}));
            put (object, NM + ".Device.Wireless", "ActiveAccessPoint", path ("/"));
            put (object, NM + ".Device.Wireless", "WirelessCapabilities", new Variant.uint32 (0x7f));
            put (object, NM + ".Device.Wireless", "Mode", new Variant.uint32 (2));
        }

        appear (object);
        list (ROOT, NM, "Devices", object, true);
        list (ROOT, NM, "AllDevices", object, true);
        mutex.unlock ();
        return object;
    }

    public void remove_device (string object) {
        mutex.lock ();
        list (ROOT, NM, "Devices", object, false);
        list (ROOT, NM, "AllDevices", object, false);
        vanish (object);
        mutex.unlock ();
    }

    public void set_device (string object, string name, Variant value) {
        set_property_of (object, NM + ".Device", name, value);
    }

    public void set_state (string object, uint32 state) {
        mutex.lock ();
        var old = objects[object][NM + ".Device"]["State"].get_uint32 ();
        put (object, NM + ".Device", "State", new Variant.uint32 (state));
        put (object, NM + ".Device", "StateReason", new Variant ("(uu)", state, 0));
        var builder = new VariantBuilder (new VariantType ("a{sv}"));
        builder.add ("{sv}", "State", new Variant.uint32 (state));
        builder.add ("{sv}", "StateReason", new Variant ("(uu)", state, 0));
        emit (object, "org.freedesktop.DBus.Properties", "PropertiesChanged",
              new Variant ("(s@a{sv}@as)", NM + ".Device", builder.end (), new Variant.strv ({})));
        emit (object, NM + ".Device", "StateChanged", new Variant ("(uuu)", state, old, 0));
        mutex.unlock ();
    }

    public string add_access_point (string device, string ssid, uint8 strength, uint32 rsn_flags) {
        mutex.lock ();
        var object = next ("AccessPoint");
        var iface = NM + ".AccessPoint";
        put (object, iface, "Ssid", bytes (ssid));
        put (object, iface, "Strength", new Variant.byte (strength));
        put (object, iface, "Flags", new Variant.uint32 (rsn_flags != 0 ? 1 : 0));
        put (object, iface, "WpaFlags", new Variant.uint32 (0));
        put (object, iface, "RsnFlags", new Variant.uint32 (rsn_flags));
        put (object, iface, "HwAddress", new Variant.string ("02:00:00:00:01:%02X".printf (counter)));
        put (object, iface, "Mode", new Variant.uint32 (2));
        put (object, iface, "Frequency", new Variant.uint32 (2412));
        appear (object);
        list (device, NM + ".Device.Wireless", "AccessPoints", object, true);
        mutex.unlock ();
        return object;
    }

    public void remove_access_point (string device, string object) {
        mutex.lock ();
        list (device, NM + ".Device.Wireless", "AccessPoints", object, false);
        vanish (object);
        mutex.unlock ();
    }

    public string add_ip4 (string address, uint32 prefix, string gateway, string[] dns) {
        mutex.lock ();
        var object = next ("IP4Config");
        var entry = new VariantBuilder (new VariantType ("a{sv}"));
        entry.add ("{sv}", "address", new Variant.string (address));
        entry.add ("{sv}", "prefix", new Variant.uint32 (prefix));
        var addresses = new VariantBuilder (new VariantType ("aa{sv}"));
        addresses.add_value (entry.end ());
        var servers = new VariantBuilder (new VariantType ("aa{sv}"));
        foreach (unowned var server in dns) {
            var one = new VariantBuilder (new VariantType ("a{sv}"));
            one.add ("{sv}", "address", new Variant.string (server));
            servers.add_value (one.end ());
        }

        put (object, NM + ".IP4Config", "AddressData", addresses.end ());
        put (object, NM + ".IP4Config", "NameserverData", servers.end ());
        put (object, NM + ".IP4Config", "Gateway", new Variant.string (gateway));
        appear (object);
        mutex.unlock ();
        return object;
    }

    public string add_ip6 (string address, uint32 prefix) {
        mutex.lock ();
        var object = next ("IP6Config");
        var entry = new VariantBuilder (new VariantType ("a{sv}"));
        entry.add ("{sv}", "address", new Variant.string (address));
        entry.add ("{sv}", "prefix", new Variant.uint32 (prefix));
        var addresses = new VariantBuilder (new VariantType ("aa{sv}"));
        addresses.add_value (entry.end ());
        put (object, NM + ".IP6Config", "AddressData", addresses.end ());
        appear (object);
        mutex.unlock ();
        return object;
    }

    // libnm returns a floating variant, which the bindings take for a reference of the caller's: sink it first
    [CCode (cname = "g_variant_ref_sink")]
    private static extern unowned Variant sink (Variant value);

    private static Variant serialise (global::NM.Connection profile) {
        var floating = profile.to_dbus (global::NM.ConnectionSerializationFlags.ALL);
        sink (floating);
        return floating;
    }

    // As libnm serialises a connection, so that the fake holds exactly what a real one would send
    public string add_connection (global::NM.Connection profile) {
        mutex.lock ();
        var object = next ("Settings");
        settings[object] = serialise (profile);
        put (object, NM + ".Settings.Connection", "Unsaved", new Variant.boolean (false));
        appear (object);
        list (SETTINGS, NM + ".Settings", "Connections", object, true);
        mutex.unlock ();
        return object;
    }

    public void set_secrets (string object, string section, string key, string value) {
        var entry = new VariantBuilder (new VariantType ("a{sv}"));
        entry.add ("{sv}", key, new Variant.string (value));
        var all = new VariantBuilder (new VariantType ("a{sa{sv}}"));
        all.add ("{s@a{sv}}", section, entry.end ());
        mutex.lock ();
        secrets[object] = all.end ();
        mutex.unlock ();
    }

    public Variant settings_of (string object) {
        mutex.lock ();
        var copy = settings[object];
        mutex.unlock ();
        return copy;
    }

    public void change_connection (string object, global::NM.Connection profile) {
        mutex.lock ();
        settings[object] = serialise (profile);
        emit (object, NM + ".Settings.Connection", "Updated", new Variant ("()"));
        mutex.unlock ();
    }

    public void remove_connection (string object) {
        mutex.lock ();
        list (SETTINGS, NM + ".Settings", "Connections", object, false);
        settings.remove (object);
        vanish (object);
        mutex.unlock ();
    }

    // state is an NMActiveConnectionState; a VPN also has a state of its own
    public string add_active (string profile, string id, string uuid, string type, uint32 state, string[] devices) {
        mutex.lock ();
        var object = next ("ActiveConnection");
        var iface = NM + ".Connection.Active";
        put (object, iface, "Connection", path (profile));
        put (object, iface, "Id", new Variant.string (id));
        put (object, iface, "Uuid", new Variant.string (uuid));
        put (object, iface, "Type", new Variant.string (type));
        put (object, iface, "State", new Variant.uint32 (state));
        put (object, iface, "Devices", paths (devices));
        put (object, iface, "Vpn", new Variant.boolean (type == "vpn"));
        if (type == "vpn") {
            put (object, NM + ".VPN.Connection", "VpnState", new Variant.uint32 (1));
        }

        appear (object);
        list (ROOT, NM, "ActiveConnections", object, true);
        foreach (unowned var device in devices) {
            set_device (device, "ActiveConnection", path (object));
        }

        mutex.unlock ();
        return object;
    }

    public void remove_active (string object, string[] devices) {
        mutex.lock ();
        foreach (unowned var device in devices) {
            set_device (device, "ActiveConnection", path ("/"));
        }

        list (ROOT, NM, "ActiveConnections", object, false);
        vanish (object);
        mutex.unlock ();
    }

    public void set_vpn_state (string object, uint32 state) {
        set_property_of (object, NM + ".VPN.Connection", "VpnState", new Variant.uint32 (state));
        emit (object, NM + ".VPN.Connection", "VpnStateChanged", new Variant ("(uu)", state, 0));
    }

    public void set_active_state (string object, uint32 state) {
        set_property_of (object, NM + ".Connection.Active", "State", new Variant.uint32 (state));
        emit (object, NM + ".Connection.Active", "StateChanged", new Variant ("(uu)", state, 0));
    }

    private DBusMessage? filter (DBusConnection bus, owned DBusMessage message, bool incoming) {
        if (!incoming || message.get_message_type () != DBusMessageType.METHOD_CALL) {
            return message;
        }

        unowned var member = message.get_member ();
        unowned var object = message.get_path ();
        var body = message.get_body ();

        mutex.lock ();
        Variant? answer = null;
        if (member == "GetManagedObjects") {
            var builder = new VariantBuilder (new VariantType ("a{oa{sa{sv}}}"));
            objects.foreach ((each) => builder.add ("{o@a{sa{sv}}}", each, interfaces_of (each)));
            answer = new Variant.tuple ({ builder.end () });
        } else if (member.has_prefix ("FindUser")) {
            answer = new Variant ("(o)", "/org/freedesktop/Accounts/User");
        } else if (member == "GetAll") {
            answer = new Variant.tuple ({ new VariantBuilder (new VariantType ("a{sv}")).end () });
        } else if (member == "Get") {
            answer = new Variant ("(v)", new Variant.int32 (0));
        } else if (member == "GetPermissions") {
            answer = new Variant.tuple ({ new VariantBuilder (new VariantType ("a{ss}")).end () });
        } else if (member == "GetSettings") {
            answer = new Variant.tuple ({ settings[object] });
        } else if (member == "GetSecrets") {
            answer = secrets[object] != null ? new Variant.tuple ({ secrets[object] }) : null;
            calls += "GetSecrets %s;".printf (object);
        } else {
            // What the panel asked for: the method, the object it was asked of, and the arguments
            calls += "%s %s %s;".printf (member, object, body != null ? body.print (false) : "");
            if (member == "ActivateConnection") {
                answer = new Variant ("(o)", ROOT + "/ActiveConnection/0");
            } else if (member == "AddAndActivateConnection") {
                answer = new Variant ("(oo)", SETTINGS + "/0", ROOT + "/ActiveConnection/0");
            } else if (member == "AddAndActivateConnection2") {
                answer = new Variant.tuple ({
                    path (SETTINGS + "/0"), path (ROOT + "/ActiveConnection/0"),
                    new VariantBuilder (new VariantType ("a{sv}")).end ()
                });
            } else if (member == "Update2") {
                settings[object] = body.get_child_value (0);
                answer = new Variant.tuple ({ new VariantBuilder (new VariantType ("a{sv}")).end () });
            } else {
                answer = new Variant ("()");
            }
        }

        var fails = failing.contains (member) && failing != "";
        mutex.unlock ();

        DBusMessage reply;
        if (fails || answer == null) {
            reply = new DBusMessage.method_error_literal (message, NM + ".Failed", "The stand-in refused");
        } else {
            reply = new DBusMessage.method_reply (message);
            reply.set_body (answer);
        }

        try {
            bus.send_message (reply, DBusSendMessageFlags.NONE, null);
        } catch (Error e) {
            error ("%s", e.message);
        }

        return null;
    }
}
