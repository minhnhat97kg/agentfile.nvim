if exists("b:current_syntax")
  finish
endif

" Load base markdown syntax so markdown elements (headers, lists, bold, code blocks) render natively
runtime! syntax/markdown.vim
unlet! b:current_syntax

" Plain text such as read_file is not a markdown error.
silent! syntax clear markdownError

" YAML Frontmatter
syntax region agentfileHeader start=/^---$/ end=/^---$/ contains=agentfileHeaderKey,agentfileHeaderVal,agentfileComment
syntax match agentfileHeaderKey /^---/ contained
syntax match agentfileHeaderKey /^[a-zA-Z0-9_]\+:/ contained
syntax match agentfileComment /#.*$/ contained

" Block markers, the context meter and tool calls are drawn by agentfile.render
" (extmarks, conceal and folds), so they have no syntax rules here.

" Highlights
highlight default link agentfileHeader Comment
highlight default link agentfileHeaderKey Keyword
highlight default link agentfileComment Comment

let b:current_syntax = "agentfile"
