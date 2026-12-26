if exists('b:current_syntax')
  finish
endif

syntax region ompChatBold start=/\*\*/ skip=/\\./ end=/\*\*/ oneline
syntax region ompChatItalic start=/\%(\*\)\@<!\*\ze[^*[:space:]]/ skip=/\\./ end=/\S\zs\*/ oneline
syntax region ompChatCode start=/\%(`\)\@<!`\%(`\)\@!/ end=/`/ oneline
syntax match ompChatLink /\[[^][]\+\]([^()]\+)/

highlight default link ompChatBold @markup.strong
highlight default link ompChatItalic @markup.italic
highlight default link ompChatCode String
highlight default link ompChatLink Underlined

let b:current_syntax = &l:syntax
