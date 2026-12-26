if exists('b:current_syntax')
  finish
endif

let s:prefix = &l:syntax ==# 'omp-magi' ? 'ompMagi' : 'ompChat'
execute 'syntax region ' . s:prefix . 'Bold start=/\*\*/ skip=/\\./ end=/\*\*/ oneline'
execute 'syntax region ' . s:prefix . 'Italic start=/\%(\*\)\@<!\*\ze[^*[:space:]]/ skip=/\\./ end=/\S\zs\*/ oneline'
execute 'syntax region ' . s:prefix . 'Code start=/\%(`\)\@<!`\%(`\)\@!/ end=/`/ oneline'
execute 'syntax match ' . s:prefix . 'Link /\[[^][]\+\]([^()]\+)/'

execute 'highlight default link ' . s:prefix . 'Bold @markup.strong'
execute 'highlight default link ' . s:prefix . 'Italic @markup.italic'
execute 'highlight default link ' . s:prefix . 'Code String'
execute 'highlight default link ' . s:prefix . 'Link Underlined'

let b:current_syntax = &l:syntax
