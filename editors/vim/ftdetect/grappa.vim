autocmd BufNewFile,BufRead *.pn set filetype=grappa
autocmd BufNewFile,BufRead * if getline(1) =~# '^#!.*\<grappa\>' | set filetype=grappa | endif
