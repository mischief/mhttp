# Lua, plus C modules: mhttp.sys and the libtls backend.
project('mhttp', 'c', version : '0.2', meson_version : '>= 0.64.0',
        license : 'ISC', default_options : ['c_std=c11', 'warning_level=2'])

lua_version = get_option('lua_version')
lua = find_program('lua' + lua_version, 'lua', required : true)
luadir = get_option('datadir') / 'lua' / lua_version

install_subdir('mhttpx', install_dir : luadir)
install_data('bin/mhttpx', 'bin/mhttpd', install_dir : get_option('bindir'),
             install_mode : 'rwxr-xr-x')
install_subdir('mhttp', install_dir : luadir,
               exclude_files : ['sys.c', 'meson.build', 'tls/libtls_core.c', 'tls/meson.build'])

# The C modules land in build/mhttp, so the build directory works as a
# cpath root for the tests.
lua_dep = dependency('lua' + lua_version, 'lua-' + lua_version, 'lua', required : false)
# OpenBSD has libtls in base, but no pkg-config file for it.
libtls_dep = dependency('libtls', required : false)
if not libtls_dep.found()
  libtls_dep = meson.get_compiler('c').find_library('tls', has_headers : ['tls.h'])
endif
cmoddir = get_option('libdir') / 'lua' / lua_version / 'mhttp'
if lua_dep.found()
  subdir('mhttp')
endif

src = meson.current_source_dir()
subdir('man')
fuzz_targets = ['parse', 'server', 'static', 'client', 'values', 'mhttpx', 'cgi', 'buf', 'tls']

foreach t : ['request', 'response', 'smuggle', 'wire', 'split', 'coro', 'url', 'router', 'errors', 'closed', 'linger', 'fields', 'io_posix', 'io_luv',
            'http', 'event', 'poll', 'tls', 'buf', 'static', 'proxy', 'cgi', 'metrics', 'pool', 'mhttpx', 'rules',
            'rockspec']
  test(t, lua, args : [files('test' / t + '.lua')],
       protocol : 'tap', workdir : src, timeout : 120,
       env : ['MHTTP_CPATH=' + meson.project_build_root()])
endforeach

# The loop tests again on poll(2), where kqueue or epoll is the default.
foreach t : ['poll', 'pool', 'proxy', 'buf', 'http', 'mhttpx', 'closed']
  test(t + '-poll', lua, args : [files('test' / t + '.lua')],
       protocol : 'tap', workdir : src, timeout : 120,
       env : ['MHTTP_CPATH=' + meson.project_build_root(), 'MHTTP_POLLER=poll'])
endforeach

# Fuzz harness. Built with afl-clang-fast it runs under afl-fuzz (see
# fuzz/run.sh); the 'fuzz' suite replays the saved corpus.
if lua_dep.found()
  lfuzz = executable('lfuzz', 'fuzz/lfuzz.c',
    dependencies : [lua_dep, meson.get_compiler('c').find_library('dl', required : false)],
    export_dynamic : true)
  foreach t : fuzz_targets
    test('fuzz-' + t, lfuzz,
         args : [files('fuzz' / t + '.lua'), src / 'fuzz' / 'corpus' / t],
         workdir : src, suite : 'fuzz', timeout : 300,
         env : ['LUA_PATH=' + src + '/?.lua;;',
                'LUA_CPATH=' + meson.project_build_root() + '/?.so;;'])
  endforeach
endif

# meson test --benchmark -v
benchmark('parse', lua, args : [files('bench/parse.lua')],
          workdir : src, timeout : 300)
foreach m : ['fork', 'event', 'poll']
  foreach c : ['1', '4', '16']
    benchmark('rps-' + m + '-' + c, lua,
              args : [files('bench/rps.lua'), m, c, get_option('bench_seconds')],
              workdir : src, timeout : 300)
  endforeach
endforeach
foreach w : ['4', '8']
  benchmark('rps-reuseport-' + w, lua,
            args : [files('bench/rps.lua'), 'reuseport', '16',
                    get_option('bench_seconds'), '13', w],
            workdir : src, timeout : 300)
endforeach
