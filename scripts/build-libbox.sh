#!/usr/bin/env bash
# build-libbox.sh — 在 Mac / GitHub Actions macOS runner 上一键构建 Libbox.xcframework
# 并放到工程引用路径 Frameworks/Libbox/（本地 Swift Package，见 project.pbxproj
# 的 XCLocalSwiftPackageReference "Frameworks/Libbox"）。
#
# 背景（2026-12-13 实查，见 BUILD_MAC.md §3）：
# - 官方 sing-box Releases 没有单独的 Libbox.xcframework 发布物（只有各平台 App/
#   二进制/dSYM），Libbox 必须从 sing-box 核心源码自建。
# - 核心 Makefile 只有 lib_apple（无 lib_ios）：`go run ./cmd/internal/build_libbox
#   -target apple`，产物含 iOS/tvOS/macOS 及模拟器切片。
# - gomobile 必须是 SagerNet fork，版本由核心 Makefile 的 lib_install 固定。
#
# 用法：bash scripts/build-libbox.sh   （在工程任意目录均可，脚本自定位工程根）
set -euo pipefail

# ---------------------------------------------------------------------------
# 固定版本（升级时只改这里，并同步 .github/workflows/build-ios.yml 的 Go 版本）
# ---------------------------------------------------------------------------
# 核心版本：与客户端固定 commit e2bc06de（2026-12-14）配套的最近发布 tag。
# 依据：客户端代码已引用 1.15 线（如 LogTextView 注释提及 1.15.0-alpha.5），
# 1.15.0-beta.1 于 2026-12-12 发布，是客户端 commit 前最后一个核心 tag。
# 注意：客户端若用了 beta.1 之后核心 main 的新 libbox API，编译会报缺符号，
# 届时把这里换成对应的核心 commit 并记录原因。
CORE_REPO="https://github.com/SagerNet/sing-box.git"
CORE_VERSION="v1.15.0-beta.1"
# Go 版本：核心在 beta.1 前的提交 "Update Go to 1.27.5"（2026-12-12）固定；
# 1.15 线最低要求 Go 1.26.11（alpha.14 发布说明）。
GO_VERSION="1.27.5"
# gomobile fork 版本：核心 Makefile lib_install 固定值（脚本会与克隆到的
# Makefile 实际内容核对，不一致就报错停下，不会悄悄用错版本）。
GOMOBILE_VERSION="v0.1.13"

# ---------------------------------------------------------------------------
# 路径
# ---------------------------------------------------------------------------
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# build/ 已被 .gitignore 忽略，核心源码克隆放这里不污染仓库。
BUILD_DIR="$PROJECT_ROOT/build/libbox"
CORE_DIR="$BUILD_DIR/sing-box"
# build_libbox 构建后会把产物拷到核心同级的 ../sing-box-for-apple（若存在）。
# 用软链把这个名字指向本工程，让上游的自动拷贝落到工程根，再由本脚本归位。
APPLE_LINK="$BUILD_DIR/sing-box-for-apple"
# 工程实际引用路径（project.pbxproj: relativePath = Frameworks/Libbox）
PACKAGE_DIR="$PROJECT_ROOT/Frameworks/Libbox"
XCFRAMEWORK_DEST="$PACKAGE_DIR/Libbox.xcframework"

fail() {
    echo "" >&2
    echo "❌ build-libbox 失败：$1" >&2
    echo "   固定版本：核心 $CORE_VERSION / Go $GO_VERSION / gomobile $GOMOBILE_VERSION" >&2
    exit 1
}

echo "==> Libbox 构建：核心 ${CORE_VERSION}，Go ${GO_VERSION}，gomobile $GOMOBILE_VERSION"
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
if [ -d "$CORE_DIR/.git" ]; then
    echo "==> 核心源码已存在，切换到 $CORE_VERSION"
    git -C "$CORE_DIR" fetch --depth 1 origin tag "$CORE_VERSION" \
        || fail "拉取核心 tag $CORE_VERSION 失败（网络问题，或该 tag 不存在）。检查网络后重试。"
    git -C "$CORE_DIR" checkout -f "$CORE_VERSION" \
        || fail "核心源码切换到 $CORE_VERSION 失败。可删掉 $CORE_DIR 后重跑脚本。"
else
    echo "==> 克隆 sing-box 核心 $CORE_VERSION"
    git clone --depth 1 --branch "$CORE_VERSION" "$CORE_REPO" "$CORE_DIR" \
        || fail "克隆核心仓库失败（网络问题，或 tag $CORE_VERSION 不存在）。检查网络后重试。"
fi
echo "    核心 commit：$(git -C "$CORE_DIR" rev-parse --short HEAD)"

# 核对 gomobile 固定版本与核心 Makefile 一致
if ! grep -q "sagernet/gomobile/cmd/gomobile@$GOMOBILE_VERSION" "$CORE_DIR/Makefile"; then
    echo "    核心 Makefile 里 lib_install 的实际内容：" >&2
    grep -A2 '^lib_install:' "$CORE_DIR/Makefile" >&2 || true
    fail "核心 $CORE_VERSION 的 Makefile 固定的 gomobile 版本与脚本的 $GOMOBILE_VERSION 不一致。请把脚本顶部 GOMOBILE_VERSION 改成上面 Makefile 里的版本再重跑。"
fi

# ---------------------------------------------------------------------------
# 3. 安装 gomobile（SagerNet fork，版本由核心 Makefile 固定）
# ---------------------------------------------------------------------------
echo "==> 安装 gomobile ${GOMOBILE_VERSION}（make lib_install）"
make -C "$CORE_DIR" lib_install \
    || fail "gomobile 安装失败。常见原因：网络拉不到 Go 模块，或 Go 版本不对（本机 ${INSTALLED_GO}，要求 ${GO_VERSION}）。"
export PATH="$(go env GOPATH)/bin:$PATH"
command -v gomobile >/dev/null 2>&1 || fail "gomobile 装完仍不在 PATH 里（$(go env GOPATH)/bin）。检查 GOPATH 设置后重试。"
command -v gobind >/dev/null 2>&1 || fail "gobind 不在 PATH 里，build_libbox 需要它。检查 make lib_install 输出后重试。"

# ---------------------------------------------------------------------------
# 4. 构建 Libbox.xcframework（核心 Makefile: lib_apple）
# ---------------------------------------------------------------------------
ln -sfn "$PROJECT_ROOT" "$APPLE_LINK"
# LIBBOX_PLATFORM 可缩小切片范围（如 CI 只需 ios,iossimulator，省 tvOS/macOS
# 两份完整 Go 链接的时间）；不设则与上游 make lib_apple 一致建全部切片。
if [ -n "${LIBBOX_PLATFORM:-}" ]; then
    echo "==> 构建 Libbox.xcframework（platform=${LIBBOX_PLATFORM}）"
    (cd "$CORE_DIR" && go run ./cmd/internal/build_libbox -target apple -platform "$LIBBOX_PLATFORM") \
        || fail "Libbox 构建失败。往上翻日志看第一条报错：常见是 Go/gomobile 版本问题或 Xcode 工具链问题。"
else
    echo "==> 构建 Libbox.xcframework（make lib_apple，含 iOS/模拟器/tvOS/macOS 切片，耗时较长）"
    make -C "$CORE_DIR" lib_apple \
        || fail "Libbox 构建失败。往上翻日志看第一条报错：常见是 Go/gomobile 版本问题或 Xcode 工具链问题。"
fi

# ---------------------------------------------------------------------------
# 5. 归位到工程引用路径 Frameworks/Libbox/
#    build_libbox 的产物落点随上游版本可能在核心目录、工程根或
#    Frameworks/Libbox，按顺序找，找到后统一放到引用路径。
# ---------------------------------------------------------------------------
FOUND=""
for candidate in \
    "$XCFRAMEWORK_DEST" \
    "$PROJECT_ROOT/Libbox.xcframework" \
    "$CORE_DIR/Libbox.xcframework"; do
    if [ -d "$candidate" ]; then
        FOUND="$candidate"
        break
    fi
done
[ -n "$FOUND" ] || fail "构建结束但找不到 Libbox.xcframework（查过 Frameworks/Libbox/、工程根、核心目录）。上游 build_libbox 的产物路径可能已变化，请看构建日志里 'copied to' 一行。"

mkdir -p "$PACKAGE_DIR"
if [ "$FOUND" != "$XCFRAMEWORK_DEST" ]; then
    echo "==> 产物归位：$FOUND -> $XCFRAMEWORK_DEST"
    rm -rf "$XCFRAMEWORK_DEST"
    mv "$FOUND" "$XCFRAMEWORK_DEST"
fi
# 工程根若留有副本（.gitignore 忽略 /Libbox.xcframework/），清掉避免混淆
[ -d "$PROJECT_ROOT/Libbox.xcframework" ] && rm -rf "$PROJECT_ROOT/Libbox.xcframework"

# 本地 Swift Package 需要 Package.swift 包装 binaryTarget。
# 若上游构建已生成则保留上游的；没有才由本脚本生成。
if [ ! -f "$PACKAGE_DIR/Package.swift" ]; then
    echo "==> 生成 $PACKAGE_DIR/Package.swift（本地包包装）"
    cat > "$PACKAGE_DIR/Package.swift" <<'SWIFT'
// swift-tools-version:5.9
// 由 scripts/build-libbox.sh 生成：把自建的 Libbox.xcframework 包装成本地
// Swift Package，供 sing-box.xcodeproj 的 Frameworks/Libbox 引用使用。
// 平台最低版本与工程部署目标一致（iOS 15.0 / macOS 13.0 / tvOS 17.0）。
import PackageDescription

let package = Package(
    name: "Libbox",
    platforms: [
        .iOS(.v15),
        .macOS(.v13),
        .tvOS(.v17),
    ],
    products: [
        .library(name: "Libbox", targets: ["Libbox"])
    ],
    targets: [
        .binaryTarget(name: "Libbox", path: "Libbox.xcframework")
    ]
)
SWIFT
fi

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
echo "   核心 ${CORE_VERSION}（commit $(git -C "$CORE_DIR" rev-parse --short HEAD)）/ Go $INSTALLED_GO / gomobile $GOMOBILE_VERSION"
echo "   下一步：xcodebuild build -scheme SFI -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO"
