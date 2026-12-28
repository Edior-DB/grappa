" Writes, for each file in $GRAPPA_LIST, one line per source line with the
" syntax group of every byte.
let s:out = []
for s:path in readfile($GRAPPA_LIST)
  execute 'edit ' . fnameescape(s:path)
  if &filetype !=# 'grappa'
    call add(s:out, 'BADFT ' . s:path . ' ' . &filetype)
  endif
  setfiletype grappa
  set filetype=grappa
  call add(s:out, 'F ' . s:path)
  for s:l in range(1, line('$'))
    call add(s:out, join(map(range(1, strlen(getline(s:l))), 'synIDattr(synID(s:l, v:val, 0), "name")'), ','))
  endfor
endfor
call writefile(s:out, $GRAPPA_OUT)
qall!
