" Vim indent file for Grappa. A line sits one shiftwidth inside the line that
" opened the innermost unclosed block (`:`), `(` or `[`. A line that starts
" with what closes it lines up with that line.
if exists('b:did_indent')
  finish
endif
let b:did_indent = 1

setlocal indentexpr=GetGrappaIndent(v:lnum)
setlocal indentkeys=0.,0),0],o,O,!^F
setlocal autoindent
let b:undo_indent = 'setl indentexpr< indentkeys< autoindent<'

if exists('*GetGrappaIndent')
  finish
endif
let s:cpo_save = &cpo
set cpo&vim

let s:start = '[^\d1-\d35\d37-\d63\d91-\d94\d96\d123-\d127]'
let s:body = '[^\d1-\d35\d37-\d47\d58-\d63\d91-\d94\d96\d123-\d127]'
" What the scan of a line steps over or looks at, in the order of the lexer:
" words, numbers, the rest of a command path, and single characters.
let s:token = '^\%(\%(/\=' . s:start . '\)\%(' . s:body . '\|[.:]' . s:body . '\)*?\='
      \ . '\|\d\+\%(\.\d\+\)\=\|\.\.\=/\|:=\|.\)'

" The tokens of a line that matter here, given the string it starts in.
" Returns [tokens, the string still open at its end].
function! s:Scan(line, quote) abort
  let found = []
  let quote = a:quote
  let i = 0
  let length = strlen(a:line)
  while i < length
    if quote !=# ''
      let end = matchend(a:line, quote ==# '"' ? '^\%(\\.\|[^"\\]\)*"' : "^\\%(''\\|[^']\\)*'", i)
      if end < 0
        break
      endif
      let quote = ''
      let i = end
      call add(found, 'x')
      continue
    endif
    let i = match(a:line, '\S', i)
    if i < 0
      break
    endif
    let token = matchstr(a:line, s:token, i)
    " A dot set off by a space inside a line is a command word (`cd ..`).
    if token =~# '^\.' && strpart(a:line, 0, i) =~# '[^[:space:].)\]]\s\+$'
      let token = 'x'
      let i = matchend(a:line, '^\.\+', i)
      call add(found, token)
      continue
    endif
    if token ==# '#'
      break
    elseif token ==# '"' || token ==# "'"
      let quote = token
    elseif index(['(', ')', '[', ']', ':', '.'], token) >= 0
      call add(found, token)
    else
      call add(found, token =~# '^\%([-+*/=|]\|:=\|and\|or\)$' ? '+' : 'x')
    endif
    let i += strlen(token)
  endwhile
  return [found, quote]
endfunction

" A line that nothing can enclose, so the scan may start there.
function! s:Restart(lnum) abort
  let lnum = prevnonblank(a:lnum - 1)
  while lnum > 0
    if getline(lnum) =~# '^\a' && synIDattr(synID(lnum, 1, 0), 'name') !~# '^grappa\%(String\|Quote\|Escape\)'
      return lnum
    endif
    let lnum = prevnonblank(lnum - 1)
  endwhile
  return 1
endfunction

" Whether this line goes on with the list of an `export`.
function! s:ExportList(lnum) abort
  let lnum = a:lnum
  while lnum > 0 && getline(lnum) =~# ',\s*\%(#.*\)\=$'
    if getline(lnum) =~# '^\s*export\s'
      return 1
    endif
    let lnum = prevnonblank(lnum - 1)
  endwhile
  return 0
endfunction

function! GetGrappaIndent(lnum) abort
  " Open blocks and brackets, each as [its opener, the line that anchors it].
  let stack = []
  let quote = ''
  " The last token of the latest line with any, and whether the line before
  " it already ended in an operator.
  let last = ''
  let continued = 0
  let previous = 0
  let lnum = s:Restart(a:lnum)
  while lnum < a:lnum
    let inside = quote !=# ''
    let [tokens, quote] = s:Scan(getline(lnum), quote)
    let anchor = lnum
    for token in tokens
      if token ==# '(' || token ==# '[' || token ==# ':'
        call add(stack, [token, anchor])
      elseif token ==# ')' || token ==# ']' || token ==# '.'
        let opener = token ==# ')' ? '(' : token ==# ']' ? '[' : ':'
        while !empty(stack)
          let top = remove(stack, -1)
          if top[0] ==# opener
            " `if (a and\n b):` — the block belongs to the `if` line.
            if opener !=# ':'
              let anchor = top[1]
            endif
            break
          endif
        endwhile
      endif
    endfor
    if !empty(tokens) && !inside
      let continued = last ==# '+'
      let last = tokens[-1]
      let previous = lnum
    elseif !empty(tokens)
      let last = tokens[-1]
    endif
    let lnum += 1
  endwhile

  if quote !=# ''
    return -1
  endif
  let line = getline(a:lnum)

  " Leading closers line up with the line that opened the outermost of them.
  let closers = substitute(matchstr(line, '^\%(\s*\%(\.\%(\.\=/\)\@!\|)\|\]\)\)*'), '\s', '', 'g')
  if closers !=# ''
    let anchor = -1
    for token in split(closers, '\zs')
      if !empty(stack)
        let anchor = remove(stack, -1)[1]
      endif
    endfor
    return anchor < 0 ? 0 : indent(anchor)
  endif

  if previous > 0 && s:ExportList(previous)
    return getline(previous) =~# '^\s*export\s' ? indent(previous) + shiftwidth() : indent(previous)
  endif

  " The second and later lines of an expression split after an operator.
  if last ==# '+' && previous > 0
    return continued ? indent(previous) : indent(previous) + shiftwidth()
  endif
  return empty(stack) ? 0 : indent(stack[-1][1]) + shiftwidth()
endfunction

let &cpo = s:cpo_save
unlet s:cpo_save
