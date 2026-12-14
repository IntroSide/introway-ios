#!/usr/bin/env bash
# build-libbox.sh — 在 Mac / GitHub Actions macOS runner 上一键构建 Libbox.xcframework
# 并放到工程引用路径 Frameworks/Libbox/（本地 Swift Package，见 project.pbxproj
# 的 XCLocalSwiftPackageReference "Frameworks/Libbox"）。
#
# 背景（2026-12-13 实查，见 BUILD_MAC.md §3）：
# - 官方 sing-box Releases 没有单独的 Libbox.xcframework 发布物（只有各平台 App/
#   二进制/dSYM），Libbox 必须从 sing-box 核心源码自建。
# - 核心 main 已从 gomobile 切到 sing-ffi：`make lib_apple`（go tool sing-ffi
#   build experimental/libbox/ffi.json）直接生成 Frameworks/Libbox Swift 包
#   （含 Swift 绑定源文件 + xcframework）。beta.1 的 gomobile 产物缺客户端
#   用到的 version()/setup()/newSetupOptions()/compareSemver()/HTTPClientRef
#   等符号（CI run 49210806527 实测），不能用。
#
# 用法：bash scripts/build-libbox.sh   （在工程任意目录均可，脚本自定位工程根）
set -euo pipefail

# ---------------------------------------------------------------------------
# 固定版本（升级时只改这里，并同步 .github/workflows/build-ios.yml 的 Go 版本）
# ---------------------------------------------------------------------------
# 核心版本：固定到核心 testing 的 commit 699650c5（2026-12-14，"Unify
# connection queries and search in libbox"），与客户端固定 commit
# e2bc06de（2026-12-14）同期。原先用的 v1.15.0-beta.1（2026-12-12）仍是
# gomobile 构建，缺 sing-ffi Swift 绑定符号，已弃用（见文件头）。
CORE_REPO="https://github.com/SagerNet/sing-box.git"
CORE_VERSION="699650c56b6268432bda5ecea7e8dfb58cc95176"
# Go 版本：核心在 beta.1 前的提交 "Update Go to 1.27.5"（2026-12-12）固定；
# 1.15 线最低要求 Go 1.26.11（alpha.14 发布说明）。
GO_VERSION="1.27.5"

# ---------------------------------------------------------------------------
# 路径
# ---------------------------------------------------------------------------
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# build/ 已被 .gitignore 忽略，核心源码克隆放这里不污染仓库。
BUILD_DIR="$PROJECT_ROOT/build/libbox"
CORE_DIR="$BUILD_DIR/sing-box"
# 工程实际引用路径（project.pbxproj: relativePath = Frameworks/Libbox）
PACKAGE_DIR="$PROJECT_ROOT/Frameworks/Libbox"
XCFRAMEWORK_DEST="$PACKAGE_DIR/Libbox.xcframework"

fail() {
    echo "" >&2
    echo "❌ build-libbox 失败：$1" >&2
    echo "   固定版本：核心 $CORE_VERSION / Go $GO_VERSION" >&2
    exit 1
}

echo "==> Libbox 构建：核心 ${CORE_VERSION}，Go ${GO_VERSION}（sing-ffi）"
echo "    工程根：$PROJECT_ROOT"

# ---------------------------------------------------------------------------
# 1. 环境检查
# ---------------------------------------------------------------------------
[ "$(uname -s)" = "Darwin" ] || fail "Libbox 的 Apple 切片只能在 macOS 上构建，当前系统是 $(uname -s)。请在 Mac 或 GitHub Actions macos runner 上运行。"
command -v xcodebuild >/dev/null 2>&1 || fail "找不到 xcodebuild。请先安装 Xcode，并运行 sudo xcode-select -s /Applications/Xcode.app 选中它。"
command -v git >/dev/null 2>&1 || fail "找不到 git。请先运行 xcode-select --install 安装命令行工具。"
command -v go >/dev/null 2>&1 || fail "找不到 Go。请安装 Go ${GO_VERSION}（https://go.dev/dl/），或在 CI 里用 actions/setup-go 装 ${GO_VERSION}。"

INSTALLED_GO="$(go version | sed -E 's/^go version go([0-9]+\.[0-9]+\.[0-9]+).*/\1/')"
echo "    本机 Go：${INSTALLED_GO}（要求 ${GO_VERSION}）"
# 版本比较：要求 >= GO_VERSION（核心 go.mod/toolchain 固定，低了必然失败；
# 高了只警告不拦截，但产物与上游固定工具链可能有差异）。
version_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }
version_ge "$INSTALLED_GO" "$GO_VERSION" || fail "Go 版本太低：本机 ${INSTALLED_GO}，要求 >= ${GO_VERSION}。请升级 Go 后重试（不要靠 GOTOOLCHAIN 自动下载，脚本已将其锁定为 local 以保证可复现）。"
[ "$INSTALLED_GO" = "$GO_VERSION" ] || echo "    ⚠️  Go 版本与固定值 $GO_VERSION 不完全一致，继续构建；正式发布请用 $GO_VERSION 复现。"

# 锁定工具链，禁止 Go 自动下载别的版本（与上游 Makefile 的 GOTOOLCHAIN=local 一致）
export GOTOOLCHAIN=local

# ---------------------------------------------------------------------------
# 2. 克隆核心到固定版本
# ---------------------------------------------------------------------------
mkdir -p "$BUILD_DIR"
if [ ! -d "$CORE_DIR/.git" ]; then
    echo "==> 初始化核心仓库 $CORE_DIR"
    git init -q "$CORE_DIR"
    git -C "$CORE_DIR" remote add origin "$CORE_REPO"
fi
echo "==> 拉取核心 commit $CORE_VERSION"
git -C "$CORE_DIR" fetch --depth 1 origin "$CORE_VERSION" \
    || fail "拉取核心 commit $CORE_VERSION 失败（网络问题，或该 commit 不存在）。检查网络后重试。"
git -C "$CORE_DIR" checkout -f FETCH_HEAD \
    || fail "核心源码切换到 $CORE_VERSION 失败。可删掉 $CORE_DIR 后重跑脚本。"
echo "    核心 commit：$(git -C "$CORE_DIR" rev-parse --short HEAD)"

# ---------------------------------------------------------------------------
# 3. 构建 Libbox 包（核心 Makefile: lib_apple -> sing-ffi）
#    OUT 指向工程 Frameworks/，sing-ffi 按 ffi.json 生成 Frameworks/Libbox/
#    （Package.swift + Swift 绑定 + Libbox.xcframework）。
#    LIBBOX_TARGET 可传给 sing-ffi --target 缩小切片范围；不设建全部切片。
# ---------------------------------------------------------------------------
echo "==> 构建 Libbox（make lib_apple，sing-ffi，OUT=$PROJECT_ROOT/Frameworks）"
rm -rf "$PACKAGE_DIR"
if [ -n "${LIBBOX_TARGET:-}" ]; then
    make -C "$CORE_DIR" lib_apple OUT="$PROJECT_ROOT/Frameworks" TARGET="$LIBBOX_TARGET" \
        || fail "Libbox 构建失败。往上翻日志看第一条报错：常见是 Go 版本或 Xcode 工具链问题。"
else
    make -C "$CORE_DIR" lib_apple OUT="$PROJECT_ROOT/Frameworks" \
        || fail "Libbox 构建失败。往上翻日志看第一条报错：常见是 Go 版本或 Xcode 工具链问题。"
fi

echo "==> Frameworks/Libbox 内容："
ls -la "$PACKAGE_DIR" | sed 's/^/    /'
[ -f "$PACKAGE_DIR/Package.swift" ] \
    || fail "sing-ffi 没有生成 $PACKAGE_DIR/Package.swift，产物结构与预期不符，看上面目录清单。"
# xcframework 位置随 sing-ffi 版本可能在包根或子目录，定位后供切片校验用。
XCFRAMEWORK_DEST="$(find "$PACKAGE_DIR" -maxdepth 3 -name '*.xcframework' -type d | head -n 1)"
[ -n "$XCFRAMEWORK_DEST" ] \
    || fail "Frameworks/Libbox 里找不到 *.xcframework，看上面目录清单。"

# ---------------------------------------------------------------------------
# 6. 校验切片：必须有 iOS 真机 arm64 + iOS 模拟器切片
# ---------------------------------------------------------------------------
echo "==> 校验 xcframework 切片："
ls "$XCFRAMEWORK_DEST" | sed 's/^/    /'
ls -d "$XCFRAMEWORK_DEST"/ios-arm64* >/dev/null 2>&1 \
    || fail "xcframework 里缺 iOS 真机切片（ios-arm64*）。产物不完整，删掉 $XCFRAMEWORK_DEST 后重跑。"
ls -d "$XCFRAMEWORK_DEST"/*simulator* >/dev/null 2>&1 \
    || fail "xcframework 里缺模拟器切片（*simulator*）。产物不完整，删掉 $XCFRAMEWORK_DEST 后重跑。"
if command -v plutil >/dev/null 2>&1 && [ -f "$XCFRAMEWORK_DEST/Info.plist" ]; then
    plutil -p "$XCFRAMEWORK_DEST/Info.plist" | grep -E "LibraryIdentifier|SupportedPlatform|SupportedArchitectures" | sed 's/^/    /' || true
fi

echo ""
echo "✅ Libbox 就绪：$XCFRAMEWORK_DEST"
echo "   核心 ${CORE_VERSION}（commit $(git -C "$CORE_DIR" rev-parse --short HEAD)）/ Go $INSTALLED_GO / sing-ffi"
echo "   下一步：xcodebuild build -scheme SFI -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO"
