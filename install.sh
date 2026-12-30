#!/bin/sh
# devflow-jump をリリースビルドし，~/.local/bin とシェル関数の置き場所へ配置する．
set -eu

projectDir="$(cd "$(dirname "$0")" && pwd)"
binDir="${DEVFLOW_BIN_DIR:-$HOME/.local/bin}"
shellDir="${DEVFLOW_SHELL_DIR:-$HOME/.local/share/devflow}"
binaryName="devflow-jump"
shellFileName="devflow-jump.zsh"

fail() {
  echo "install.sh: $1" >&2
  exit 1
}

# 途中で失敗しても壊れたファイルを残さないよう，一時ファイルへ写してから置き換える．
placeFile() {
  source="$1"
  destination="$2"
  mode="$3"
  temporary="$destination.tmp.$$"
  cp "$source" "$temporary" || fail "コピーに失敗しました：$destination"
  chmod "$mode" "$temporary" || fail "権限を設定できません：$destination"
  mv -f "$temporary" "$destination" || fail "配置に失敗しました：$destination"
}

# 配置先に PATH が通っていなければ，シェル関数から devflow-jump を呼び出せない．
isBinDirInPath() {
  case ":$PATH:" in
    *":$binDir:"*) return 0 ;;
    *) return 1 ;;
  esac
}

# .zshrc は書き換えず，追加する行だけを示す．
printShellSetup() {
  echo "次の行を ~/.zshrc へ追加し，新しいターミナルを開いてください．"
  isBinDirInPath || echo "  export PATH=\"$binDir:\$PATH\""
  echo "  source \"$shellDir/$shellFileName\""
}

command -v swift >/dev/null 2>&1 || fail "swift が見つかりません．Xcode 16 以降か，同じ世代の Command Line Tools を導入してください．"

cd "$projectDir"
swift build -c release || fail "ビルドに失敗しました．"
buildDir="$(swift build -c release --show-bin-path)"

mkdir -p "$binDir" "$shellDir"
placeFile "$buildDir/$binaryName" "$binDir/$binaryName" 755
placeFile "$projectDir/shell/$shellFileName" "$shellDir/$shellFileName" 644

echo "配置しました：$binDir/$binaryName"
printShellSetup
