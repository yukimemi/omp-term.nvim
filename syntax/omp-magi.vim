if exists('b:current_syntax')
  finish
endif

syntax region ompMagiBold start=/\*\*/ skip=/\\./ end=/\*\*/ oneline
syntax region ompMagiItalic start=/\%(\*\)\@<!\*\%(\*\)\@!/ skip=/\\./ end=/\*/ oneline
syntax region ompMagiCode start=/\%(`\)\@<!`\%(`\)\@!/ end=/`/ oneline
syntax match ompMagiLink /\[[^][]\+\]([^()]\+)/

highlight default ompMagiBold cterm=bold gui=bold
highlight default ompMagiItalic cterm=italic gui=italic
highlight default link ompMagiCode String
highlight default link ompMagiLink Underlined

let b:current_syntax = 'omp-magi'
