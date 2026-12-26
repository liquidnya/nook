# How the portal bridge finds and starts the guest's own application for a link:
#   find SCHEME      print the desktop entry and its name, NUL-terminated, if any
#   open ENTRY LINK  start that entry, passing on XDG_ACTIVATION_TOKEN
{
  pkgs,
  name,
  # The command environment and application scope that `nk launch` uses.
  entry,
  applicationScope,
}:
let
  # Ask GLib directly: the bridge serves the portal that `gio open` and
  # `xdg-open` would call. nook-desktop-launch turns links into GFiles, which
  # GVfs rewrites: "mailto:a@b" becomes "mailto:///a@b". So start the entry
  # here. The command environment already names the guest's own bus.
  application =
    pkgs.runCommandCC "nook-link-application"
      {
        nativeBuildInputs = [ pkgs.pkg-config ];
        buildInputs = [ pkgs.glib ];
      }
      ''
        mkdir -p "$out/bin"
        $CC -O2 -Wall -Werror -x c - -o "$out/bin/nook-link-application" \
          $(pkg-config --cflags --libs gio-unix-2.0) <<'EOF'
        #include <gio/gdesktopappinfo.h>
        #include <gio/gio.h>
        #include <stdio.h>

        static int find(const char *scheme) {
          GAppInfo *info = g_app_info_get_default_for_uri_scheme(scheme);
          if (info == NULL)
            return 0;
          const char *entry = g_desktop_app_info_get_filename(G_DESKTOP_APP_INFO(info));
          if (entry == NULL)
            return 1;
          printf("%s%c%.256s%c", entry, 0, g_app_info_get_display_name(info), 0);
          g_object_unref(info);
          return 0;
        }

        static int open_link(const char *entry, char *link) {
          GDesktopAppInfo *info = g_desktop_app_info_new_from_filename(entry);
          if (info == NULL) {
            g_printerr("nook: cannot load desktop entry %s\n", entry);
            return 1;
          }
          GList links = { link, NULL, NULL };
          GError *error = NULL;
          gboolean launched = g_app_info_launch_uris(G_APP_INFO(info), &links, NULL, &error);
          if (!launched) {
            g_printerr("nook: cannot launch %s: %s\n", entry, error->message);
            g_error_free(error);
          }
          // GLib only queues D-Bus activation. Send it before exiting.
          GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
          if (bus != NULL) {
            g_dbus_connection_flush_sync(bus, NULL, NULL);
            g_object_unref(bus);
          }
          g_object_unref(info);
          return launched ? 0 : 1;
        }

        int main(int argc, char **argv) {
          if (argc == 3 && g_str_equal(argv[1], "find"))
            return find(argv[2]);
          if (argc == 4 && g_str_equal(argv[1], "open"))
            return open_link(argv[2], argv[3]);
          g_printerr("usage: nook-link-application find SCHEME | open DESKTOP-FILE LINK\n");
          return 2;
        }
        EOF
      '';
in
pkgs.writeShellScript "nook-link-opener-${name}" ''
  set -eu
  # Leave only what sandbox commands get as well. `entry` sets the rest.
  unset RUST_BACKTRACE NOOK_SANDBOX NOOK_GUEST_CHOOSER NOOK_ASK_CHOOSER NOOK_LINK_OPENER NOOK_ASK_LINK
  if [ -n "''${XDG_ACTIVATION_TOKEN-}" ]; then
    export DESKTOP_STARTUP_ID="$XDG_ACTIVATION_TOKEN"
  fi
  case "$1" in
    find)
      exec ${entry} ${application}/bin/nook-link-application find "$2"
      ;;
    open)
      # The bridge's own errors are copied to the host's journal. Keep what
      # applications print in the guest's.
      exec ${pkgs.systemd}/bin/systemd-cat --identifier=nook-link \
        ${entry} ${applicationScope} \
        ${application}/bin/nook-link-application open "$2" "$3"
      ;;
  esac
  exit 2
''
