if exists('b:current_syntax')
  finish
endif

syntax region ompMagiBold start=/\*\*/ skip=/\\./ end=/\*\*/ oneline
syntax region ompMagiItalic start=/\%(\*\)\@<!\*\ze[^*[:space:]]/ skip=/\\./ end=/\S\zs\*/ oneline
syntax region ompMagiCode start=/\%(`\)\@<!`\%(`\)\@!/ end=/`/ oneline
syntax match ompMagiLink /\[[^][]\+\]([^()]\+)/

highlight default link ompMagiBold @markup.strong
highlight default link ompMagiItalic @markup.italic
highlight default link ompMagiCode String
highlight default link ompMagiLink Underlined

let b:current_syntax = 'omp-magi'
