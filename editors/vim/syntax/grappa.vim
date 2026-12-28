" Vim syntax file for Grappa. It follows the lexer, `tokenize` in
" core/frontend.zig: a word takes in inner `.` and `:` and one final `?`.
if exists('b:current_syntax')
  finish
endif
let s:cpo_save = &cpo
set cpo&vim

syntax case match
syntax sync fromstart

" Of the items that start at one place, the last defined wins.
syntax match grappaOperator "[-=+*/%~!<>|^&?]"
syntax match grappaWord "[^\d1-\d35\d37-\d63\d91-\d94\d96\d123-\d127]\%([^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|[.:][^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\)*?\="
syntax match grappaGlobal "[A-Z]\%([^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|[.:][^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\)*?\="
syntax match grappaConditional "\%(if\|elsif\|else\)\%([^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|[.:][^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|?\)\@!"
syntax match grappaRepeat "\%(while\|loop\)\%([^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|[.:][^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|?\)\@!"
syntax match grappaStatement "\%(return\|break\|continue\)\%([^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|[.:][^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|?\)\@!"
syntax match grappaKeyword "\%(load\|export\|extend\|async\|await\)\%([^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|[.:][^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|?\)\@!"
syntax match grappaKeyword "\%([\"\']\s*\)\@<=as\%([^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|[.:][^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|?\)\@!\%(\s\+[^\d1-\d35\d37-\d63\d91-\d94\d96\d123-\d127]\)\@="
syntax match grappaLogical "\%(and\|or\|not\|catch\)\%([^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|[.:][^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|?\)\@!"
syntax match grappaConstant "\%(nil\|true\|false\)\%([^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|[.:][^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|?\)\@!"
syntax match grappaClass "\%(Class\|Mixin\)\%([^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|[.:][^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|?\)\@!"
syntax match grappaBuiltin "\%(say\|print\|raise\)\%([^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|[.:][^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|?\)\@!"
syntax match grappaSelf "\%(self\)\%([^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|[.:][^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|?\)\@!"
syntax match grappaPath "/\%C[^\d1-\d35\d37-\d63\d91-\d94\d96\d123-\d127]\%([^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\|[.:][^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]\)*?\="
syntax match grappaNumber "0[xX]\x\+\|\d\+\%(\.\d\+\)\=\%([eE][+-]\=\d\+\)\="
syntax match grappaComment "#.*$" contains=@Spell

syntax match grappaQuote "''" contained
syntax match grappaEscape "\\\%(u\x\{4}\|U{\x\+}\|.\)" contained
syntax region grappaString matchgroup=grappaStringStart start=+'\%C+ skip=+''+ matchgroup=grappaStringEnd end=+'\%C+ contains=grappaQuote
syntax region grappaString matchgroup=grappaStringStart start=+"\%C+ skip=+\\.+ matchgroup=grappaStringEnd end=+"\%C+ contains=grappaEscape

highlight default link grappaComment Comment
highlight default link grappaString String
highlight default link grappaStringStart String
highlight default link grappaStringEnd String
highlight default link grappaQuote SpecialChar
highlight default link grappaEscape SpecialChar
highlight default link grappaNumber Number
highlight default link grappaPath Identifier
highlight default link grappaGlobal Type
highlight default link grappaConditional Conditional
highlight default link grappaRepeat Repeat
highlight default link grappaStatement Statement
highlight default link grappaKeyword Keyword
highlight default link grappaLogical Operator
highlight default link grappaConstant Constant
highlight default link grappaClass Structure
highlight default link grappaBuiltin Function
highlight default link grappaSelf Special
highlight default link grappaOperator Operator

let b:current_syntax = 'grappa'
let &cpo = s:cpo_save
unlet s:cpo_save
