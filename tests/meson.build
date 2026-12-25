# Built only for `meson test`; the program is declared in the top meson.build
test_schemas = custom_target('test-schemas',
    input: files('fixtures' / 'proxy.gschema.xml'),
    output: 'gschemas.compiled',
    command: [find_program('sh'), '-c', 'cp "$1" "$0" && glib-compile-schemas "$0"', '@OUTDIR@', '@INPUT@'],
    build_by_default: false
)

test_env = environment()
test_env.set('GSETTINGS_BACKEND', 'memory')
test_env.set('GSETTINGS_SCHEMA_DIR', meson.current_build_dir())
# Never the machine's own network services
test_env.set('DBUS_SYSTEM_BUS_ADDRESS', 'unix:path=/nonexistent')

test('panel', test_program, env: test_env, depends: test_schemas, timeout: 120)

# The device pages against a stand-in NetworkManager, with a file in place of /dev/rfkill
test('devices', devices_test_program, env: test_env, depends: test_schemas, timeout: 180)
