/*
 * Copyright 2026 Oculus Desktop
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU Lesser General Public License as published by
 * the Free Software Foundation, either version 2.1 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
 * GNU Lesser General Public License for more details.
 */

/* The session service from oculus-tailscale. Tailscale is not a NetworkManager connection, so this page talks to
 * that service instead of libnm. */
[DBus (name = "com.oculusdesktop.Tailscale1")]
private interface Network.TailscaleService : Object {
    public abstract string state { owned get; }
    [DBus (name = "AuthURL")]
    public abstract string auth_url { owned get; }
    public abstract string self_name { owned get; }
    [DBus (name = "SelfIP")]
    public abstract string self_ip { owned get; }
    public abstract string tailnet { owned get; }
    [DBus (name = "MagicDNS")]
    public abstract bool magic_dns { get; }
    [DBus (name = "MagicDNSSuffix")]
    public abstract string magic_dns_suffix { owned get; }
    public abstract string exit_node { owned get; }
    [DBus (name = "ExitNodeAllowLAN")]
    public abstract bool exit_node_allow_lan { get; }
    public abstract bool exit_node_paused { get; }
    [DBus (name = "SSH")]
    public abstract bool ssh { get; }
    public abstract string peers { owned get; }

    public abstract async void up () throws GLib.Error;
    public abstract async void down () throws GLib.Error;
    public abstract async void logout () throws GLib.Error;
    [DBus (name = "SetAcceptDNS")]
    public abstract async void change_accept_dns (bool enabled) throws GLib.Error;
    [DBus (name = "SetSSH")]
    public abstract async void change_ssh (bool enabled) throws GLib.Error;
    [DBus (name = "SetExitNodeAllowLAN")]
    public abstract async void change_exit_node_allow_lan (bool enabled) throws GLib.Error;
    [DBus (name = "SetExitNode")]
    public abstract async void change_exit_node (string node) throws GLib.Error;
    public abstract async void send_files (string device, string[] paths) throws GLib.Error;
}

public class Network.TailscalePage : Network.Widgets.Page {
    private const string HELPER = "/usr/libexec/oculus-tailscale";

    private TailscaleService? service = null;
    private Gtk.Stack stack;
    private Granite.Placeholder off_placeholder;
    private Gtk.Button turn_on_button;
    private Gtk.Spinner spinner;
    private Gtk.Button login_button;
    private Gtk.Label error_label;

    private Adw.SwitchRow dns_row;
    private Adw.SwitchRow ssh_row;
    private Adw.ComboRow exit_row;
    private Adw.SwitchRow lan_row;
    private Adw.ActionRow paused_row;
    private Adw.ActionRow self_row;
    private Adw.PreferencesGroup peers_group;
    private Gtk.StringList exit_model;
    private string[] exit_addresses = {};
    private Adw.ActionRow[] peer_rows = {};

    private bool updating = false;
    private bool login_requested = false;
    private string opened_auth_url = "";

    public TailscalePage () {
        Object (
            title: _("Tailscale"),
            description: _("Tailscale connects your devices over a private, encrypted network. Share files, reach your other computers by name, and route your traffic through a device you trust."),
            icon: new ThemedIcon ("network-vpn"),
            activatable: true
        );
    }

    construct {
        // Switched off, or not installed
        turn_on_button = new Gtk.Button.with_label (_("Turn On Tailscale")) {
            halign = CENTER
        };
        turn_on_button.add_css_class (Granite.STYLE_CLASS_SUGGESTED_ACTION);
        turn_on_button.clicked.connect (turn_on);

        off_placeholder = new Granite.Placeholder (_("Tailscale Is Off")) {
            description = _("Turn it on and sign in to join your tailnet."),
            icon = new ThemedIcon ("network-vpn-disabled")
        };
        off_placeholder.append_button (turn_on_button) ;

        // Needs sign in
        login_button = new Gtk.Button.with_label (_("Sign In")) {
            halign = CENTER
        };
        login_button.add_css_class (Granite.STYLE_CLASS_SUGGESTED_ACTION);
        login_button.clicked.connect (sign_in);

        spinner = new Gtk.Spinner () {
            halign = CENTER
        };

        var login_box = new Gtk.Box (VERTICAL, 12) {
            halign = CENTER,
            valign = CENTER
        };
        login_box.append (new Granite.Placeholder (_("Sign In to Tailscale")) {
            description = _("Your browser opens a page where you can sign in. This page updates once you are connected."),
            icon = new ThemedIcon ("avatar-default")
        });
        login_box.append (login_button);
        login_box.append (spinner);

        // Connected
        dns_row = new Adw.SwitchRow () {
            title = _("MagicDNS"),
            subtitle = _("Reach devices by name instead of address")
        };
        dns_row.notify["active"].connect (() => {
            if (!updating) {
                call.begin (() => service.change_accept_dns.begin (dns_row.active));
            }
        });

        ssh_row = new Adw.SwitchRow () {
            title = _("Tailscale SSH"),
            subtitle = _("Let other devices on your tailnet connect to this computer with SSH")
        };
        ssh_row.notify["active"].connect (() => {
            if (!updating) {
                call.begin (() => service.change_ssh.begin (ssh_row.active));
            }
        });

        exit_model = new Gtk.StringList (null);
        exit_row = new Adw.ComboRow () {
            title = _("Exit Node"),
            subtitle = _("Send all your internet traffic through another device"),
            model = exit_model
        };
        exit_row.notify["selected"].connect (() => {
            if (updating || exit_row.selected >= exit_addresses.length) {
                return;
            }
            var address = exit_addresses[exit_row.selected];
            call.begin (() => service.change_exit_node.begin (address));
        });

        lan_row = new Adw.SwitchRow () {
            title = _("Allow Local Network Access"),
            subtitle = _("Keep reaching printers and devices on this network while using an exit node")
        };
        lan_row.notify["active"].connect (() => {
            if (!updating) {
                call.begin (() => service.change_exit_node_allow_lan.begin (lan_row.active));
            }
        });

        paused_row = new Adw.ActionRow () {
            title = _("Exit Node Paused"),
            subtitle = _("Turned off while you sign in to this network. It turns back on once you are online."),
            visible = false
        };
        paused_row.add_prefix (new Gtk.Image.from_icon_name ("media-playback-pause-symbolic"));

        var network_group = new Adw.PreferencesGroup () {
            title = _("Network")
        };
        network_group.add (dns_row);
        network_group.add (exit_row);
        network_group.add (lan_row);
        network_group.add (paused_row);
        network_group.add (ssh_row);

        self_row = new Adw.ActionRow ();
        var copy_self = copy_button ();
        copy_self.clicked.connect (() => copy (service.self_ip));
        self_row.add_suffix (copy_self);

        var sign_out_button = new Gtk.Button.with_label (_("Sign Out")) {
            valign = CENTER
        };
        sign_out_button.clicked.connect (() => call.begin (() => service.logout.begin ()));
        var sign_out_row = new Adw.ActionRow () {
            title = _("Tailnet"),
        };
        sign_out_row.add_suffix (sign_out_button);
        bind_property ("tailnet-name", sign_out_row, "subtitle", SYNC_CREATE);

        var turn_off_button = new Gtk.Button.with_label (_("Turn Off…")) {
            valign = CENTER
        };
        turn_off_button.add_css_class (Granite.STYLE_CLASS_DESTRUCTIVE_ACTION);
        turn_off_button.clicked.connect (turn_off);
        var turn_off_row = new Adw.ActionRow () {
            title = _("Tailscale Service"),
            subtitle = _("Disconnect and stop Tailscale until you turn it on again")
        };
        turn_off_row.add_suffix (turn_off_button);

        var this_device_group = new Adw.PreferencesGroup () {
            title = _("This Device")
        };
        this_device_group.add (self_row);
        this_device_group.add (sign_out_row);
        this_device_group.add (turn_off_row);

        peers_group = new Adw.PreferencesGroup () {
            title = _("Devices"),
            description = _("Other devices on your tailnet")
        };

        error_label = new Gtk.Label ("") {
            wrap = true,
            xalign = 0,
            visible = false
        };
        error_label.add_css_class (Granite.STYLE_CLASS_ERROR);

        var connected_box = new Gtk.Box (VERTICAL, 24) {
            margin_top = 12,
            margin_bottom = 12,
            margin_start = 12,
            margin_end = 12
        };
        connected_box.append (error_label);
        connected_box.append (network_group);
        connected_box.append (this_device_group);
        connected_box.append (peers_group);

        var connected_scrolled = new Gtk.ScrolledWindow () {
            child = new Adw.Clamp () {
                child = connected_box,
                maximum_size = 640
            }
        };

        stack = new Gtk.Stack ();
        stack.add_named (off_placeholder, "off");
        stack.add_named (login_box, "login");
        stack.add_named (connected_scrolled, "connected");

        child = stack;

        status_switch.notify["active"].connect (switch_toggled);

        connect_service.begin ();
    }

    /* Name shown under "Tailnet" */
    public string tailnet_name { get; private set; default = ""; }

    private async void connect_service () {
        try {
            service = yield Bus.get_proxy<TailscaleService> (
                BusType.SESSION, "com.oculusdesktop.tailscale", "/com/oculusdesktop/Tailscale1"
            );
            ((DBusProxy) service).g_properties_changed.connect (() => refresh ());
        } catch (Error e) {
            warning ("Could not reach the Tailscale service: %s", e.message);
        }
        refresh ();
    }

    /* Runs a request against the service and shows a failure on the page instead of dropping it. */
    private delegate void Request ();
    private void call (Request request) {
        if (service == null) {
            return;
        }
        error_label.visible = false;
        request ();
    }

    private void refresh () {
        updating = true;

        if (service == null) {
            show_off (_("Unavailable"), ERROR);
            updating = false;
            return;
        }

        switch (service.state) {
            case "Running":
                show_connected ();
                break;
            case "NeedsLogin":
            case "NeedsMachineAuth":
                show_login ();
                break;
            case "Starting":
                status = _("Connecting…");
                status_type = WARNING;
                status_switch.active = true;
                status_switch.sensitive = false;
                break;
            case "Stopped":
                status = _("Disconnected");
                status_type = OFFLINE;
                status_switch.sensitive = true;
                status_switch.active = false;
                stack.visible_child_name = "connected";
                fill_connected ();
                break;
            case "Unavailable":
                show_off (_("Not installed"), ERROR);
                turn_on_button.sensitive = false;
                break;
            default:
                show_off (_("Off"), OFFLINE);
                turn_on_button.sensitive = true;
                break;
        }

        updating = false;
    }

    private void show_off (string text, Switchboard.SettingsPage.StatusType type) {
        status = text;
        status_type = type;
        status_switch.sensitive = type != ERROR;
        status_switch.active = false;
        stack.visible_child_name = "off";
        spinner.spinning = false;
    }

    private void show_login () {
        status = _("Sign in required");
        status_type = WARNING;
        status_switch.sensitive = true;
        status_switch.active = true;
        stack.visible_child_name = "login";
        spinner.spinning = login_requested;

        var url = service.auth_url;
        if (login_requested && url != "" && url != opened_auth_url) {
            opened_auth_url = url;
            try {
                AppInfo.launch_default_for_uri (url, null);
            } catch (Error e) {
                warning ("Could not open the sign-in page: %s", e.message);
            }
        }
    }

    private void show_connected () {
        login_requested = false;
        opened_auth_url = "";
        spinner.spinning = false;
        status = _("Connected");
        status_type = SUCCESS;
        status_switch.sensitive = true;
        status_switch.active = true;
        stack.visible_child_name = "connected";
        fill_connected ();
    }

    private void fill_connected () {
        tailnet_name = service.tailnet;
        notify_property ("tailnet-name");

        dns_row.active = service.magic_dns;
        ssh_row.active = service.ssh;
        lan_row.active = service.exit_node_allow_lan;
        lan_row.sensitive = service.exit_node != "";
        paused_row.visible = service.exit_node_paused;

        var suffix = service.magic_dns_suffix;
        dns_row.subtitle = suffix != "" ? _("Reach devices by name, such as name.%s").printf (suffix)
                                        : _("Reach devices by name instead of address");

        self_row.title = service.self_name;
        self_row.subtitle = service.self_ip;

        // Exit nodes and the peer list come from the same JSON
        int previous = exit_model.get_n_items ();
        exit_model.splice (0, previous, null);
        exit_addresses = {};
        exit_model.append (_("None"));
        exit_addresses += "";
        uint selected = 0;

        foreach (var row in peer_rows) {
            peers_group.remove (row);
        }
        peer_rows = {};

        try {
            var parser = new Json.Parser ();
            parser.load_from_data (service.peers);
            foreach (var element in parser.get_root ().get_array ().get_elements ()) {
                var peer = element.get_object ();
                var name = peer.get_string_member ("name");
                var ip = peer.get_string_member ("ip");
                var online = peer.get_boolean_member ("online");

                if (peer.get_boolean_member ("exit_node_option")) {
                    exit_model.append (online ? name : _("%s (offline)").printf (name));
                    exit_addresses += ip;
                    if (peer.get_boolean_member ("exit_node") || (service.exit_node != "" && service.exit_node == ip)) {
                        selected = exit_addresses.length - 1;
                    }
                }

                add_peer_row (peer, name, ip, online);
            }
        } catch (Error e) {
            warning ("Could not read the Tailscale devices: %s", e.message);
        }

        exit_row.selected = selected;
        exit_row.sensitive = exit_addresses.length > 1 || selected != 0;
    }

    private void add_peer_row (Json.Object peer, string name, string ip, bool online) {
        var os = peer.get_string_member ("os");
        string path;
        if (!online) {
            path = _("Offline");
        } else if (peer.get_boolean_member ("direct")) {
            path = _("Direct connection");
        } else if (peer.get_string_member ("relay") != "") {
            path = _("Relayed");
        } else {
            path = _("Online");
        }

        var row = new Adw.ActionRow () {
            title = name,
            subtitle = os != "" ? "%s · %s · %s".printf (ip, os, path) : "%s · %s".printf (ip, path),
            sensitive = true
        };
        row.add_prefix (new Gtk.Image.from_icon_name (online ? "emblem-enabled" : "emblem-disabled"));

        var send_button = new Gtk.Button.from_icon_name ("document-send-symbolic") {
            valign = CENTER,
            tooltip_text = _("Send Files…"),
            has_frame = false,
            sensitive = online
        };
        send_button.clicked.connect (() => send_files (name, ip));
        row.add_suffix (send_button);

        var copy_ip = copy_button ();
        copy_ip.clicked.connect (() => copy (ip));
        row.add_suffix (copy_ip);

        peers_group.add (row);
        peer_rows += row;
    }

    private Gtk.Button copy_button () {
        return new Gtk.Button.from_icon_name ("edit-copy-symbolic") {
            valign = CENTER,
            tooltip_text = _("Copy Address"),
            has_frame = false
        };
    }

    private void copy (string text) {
        get_clipboard ().set_text (text);
    }

    private void send_files (string name, string ip) {
        var dialog = new Gtk.FileDialog () {
            title = _("Send to %s").printf (name)
        };
        dialog.open_multiple.begin ((Gtk.Window) get_root (), null, (obj, res) => {
            try {
                var files = dialog.open_multiple.end (res);
                string[] paths = {};
                for (uint i = 0; i < files.get_n_items (); i++) {
                    paths += ((File) files.get_item (i)).get_path ();
                }
                call (() => service.send_files.begin (ip, paths));
            } catch (Error e) {
                // dismissed
            }
        });
    }

    private void switch_toggled () {
        if (updating || service == null) {
            return;
        }

        var state = service.state;
        if (status_switch.active) {
            if (state == "Disabled") {
                turn_on ();
            } else {
                sign_in ();
            }
        } else if (state == "Running" || state == "Starting") {
            call (() => service.down.begin ());
        }
    }

    private void sign_in () {
        login_requested = true;
        opened_auth_url = "";
        spinner.spinning = true;
        call (() => service.up.begin ((obj, res) => {
            try {
                service.up.end (res);
            } catch (Error e) {
                show_error (e.message);
            }
        }));
        refresh ();
    }

    private void turn_on () {
        turn_on_button.sensitive = false;
        run_helper.begin ("enable", (obj, res) => {
            if (run_helper.end (res)) {
                sign_in ();
            } else {
                turn_on_button.sensitive = true;
                refresh ();
            }
        });
    }

    private void turn_off () {
        var dialog = new Granite.MessageDialog.with_image_from_icon_name (
            _("Turn Off Tailscale?"),
            _("This disconnects from your tailnet and stops the Tailscale service. You stay signed in, and turning it on again reconnects."),
            "network-vpn-disabled",
            Gtk.ButtonsType.CANCEL
        ) {
            modal = true,
            transient_for = (Gtk.Window) get_root ()
        };
        var confirm = dialog.add_button (_("Turn Off"), Gtk.ResponseType.ACCEPT);
        confirm.add_css_class (Granite.STYLE_CLASS_DESTRUCTIVE_ACTION);
        dialog.response.connect ((response) => {
            dialog.destroy ();
            if (response == Gtk.ResponseType.ACCEPT) {
                run_helper.begin ("disable", (obj, res) => {
                    run_helper.end (res);
                    refresh ();
                });
            }
        });
        dialog.present ();
    }

    private async bool run_helper (string verb) {
        try {
            var process = new Subprocess (SubprocessFlags.STDERR_PIPE, "pkexec", HELPER, verb);
            string? stderr_text;
            yield process.communicate_utf8_async (null, null, null, out stderr_text);
            if (!process.get_successful ()) {
                // 126 and 127: the user dismissed the authentication prompt
                if (process.get_exit_status () != 126 && process.get_exit_status () != 127) {
                    show_error ((stderr_text ?? "").strip ());
                }
                return false;
            }
            return true;
        } catch (Error e) {
            show_error (e.message);
            return false;
        }
    }

    private void show_error (string message) {
        error_label.label = message;
        error_label.visible = message != "";
    }

    public override void update_status () {
    }

    protected override void update_switch () {
    }

    protected override void control_switch_activated () {
    }
}
