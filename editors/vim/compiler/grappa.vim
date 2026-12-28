" Vim compiler file: :make runs `grappa check` on the current file.
" g:grappa_command names the executable (default: grappa on PATH).
if exists('current_compiler')
  finish
endif
let current_compiler = 'grappa'
let s:cpo_save = &cpo
set cpo&vim

if exists(':CompilerSet') != 2
  command -nargs=* CompilerSet setlocal <args>
endif

let s:grappa = shellescape(get(g:, 'grappa_command', 'grappa'), 1)
execute 'CompilerSet makeprg=' . escape(s:grappa . ' check %:S', ' \|"')
CompilerSet errorformat=%f:%l:%c:\ %tarning:\ %m,%f:%l:%c:\ %m

let &cpo = s:cpo_save
unlet s:cpo_save s:grappa
