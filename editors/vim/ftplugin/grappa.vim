" Vim filetype plugin for Grappa
if exists('b:did_ftplugin')
  finish
endif
let b:did_ftplugin = 1
let s:cpo_save = &cpo
set cpo&vim

setlocal commentstring=#\ %s
setlocal comments=:#
setlocal formatoptions-=t formatoptions+=croql
setlocal suffixesadd=.pn
setlocal iskeyword=@,48-57,_,$,@-@,128-167,192-255
let b:undo_ftplugin = 'setl commentstring< comments< formatoptions< suffixesadd< iskeyword<'
      \ . ' makeprg< errorformat< | unlet! b:current_compiler'

compiler grappa

let &cpo = s:cpo_save
unlet s:cpo_save
