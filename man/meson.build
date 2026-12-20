man_pages = files('mhttpd.8', 'mhttpx.8', 'mhttpx.conf.5')
install_man(man_pages)

# `meson test -C build --suite docs` lints the pages, and checks that
# mhttpx.conf.5 has an entry for each config field.
mandoc = find_program('mandoc', required : false)
if mandoc.found()
  test('man-lint', mandoc, args : ['-Tlint', '-Wwarning'] + man_pages,
       suite : 'docs')
endif
test('conf-coverage', lua,
     args : [files('check-conf.lua'), files('mhttpx.conf.5')],
     workdir : src, suite : 'docs',
     env : ['LUA_PATH=' + src + '/?.lua;' + src + '/?/init.lua;;',
            'LUA_CPATH=' + meson.project_build_root() + '/?.so;;'])
