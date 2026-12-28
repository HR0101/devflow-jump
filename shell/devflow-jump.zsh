# devflow-jump のシェル関数．.zshrc から source して使う．

# devflow-jump が返した1行の命令を実行する．パスは空白を含みうるため必ず最後に置かれる．
_devflowJumpApply() {
  local verb="${1%% *}" rest="${1#* }"
  case "$verb" in
    CD) cd -- "$rest" ;;
    FOCUS) { (( $+commands[pane-ctl] )) && pane-ctl focus "${rest%% *}" } || cd -- "${rest#* }" ;;
    EXEC)
      local cli="${rest%% *}" target="${rest#* }"
      cd -- "${target#* }" && command devflow-jump launch "$cli" "${target%% *}" ;;
  esac
}

j() { local line; line="$(command devflow-jump j "$@")" || return; _devflowJumpApply "$line" }
rs() { local line; line="$(command devflow-jump rs "$@")" || return; _devflowJumpApply "$line" }
