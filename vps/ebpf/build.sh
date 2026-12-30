#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
# 本脚本遵循 GNU GPL v2.0，许可证全文见同目录的 LICENSE。
# ==============================================================================
# 可复现构建脚本：编译 vps/ebpf/tcp_fp_macos.c -> vps/ebpf/tcp_fp_macos.o
# 并输出 SHA256 与同步更新管理器脚本内嵌 base64（可选 --sync-manager）
# ==============================================================================
set -euo pipefail

SCRIPT_DIR=""
REPO_ROOT=""
SRC_FILE=""
OUT_OBJ=""
OUT_SHA=""
MANAGER_SCRIPT=""

init_paths() {
    if [ -n "${BASH_SOURCE[0]:-}" ]; then
        SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    else
        SCRIPT_DIR="${PWD}/vps/ebpf"
    fi
    REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
    SRC_FILE="${SCRIPT_DIR}/tcp_fp_macos.c"
    OUT_OBJ="${SCRIPT_DIR}/tcp_fp_macos.o"
    OUT_SHA="${SCRIPT_DIR}/tcp_fp_macos.o.sha256"
    MANAGER_SCRIPT="${REPO_ROOT}/vps/tcp-fp-macos-manager.sh"
}

SYNC_MANAGER=false
CLANG_BIN="${CLANG:-}"

usage() {
    cat <<'EOF'
用法：
  bash vps/ebpf/build.sh [--clang /path/to/clang] [--sync-manager]

选项：
  --clang PATH     指定支持 bpfel 目标的 clang 路径（默认自动探测 Homebrew LLVM 与 PATH）
  --sync-manager   编译完成后自动同步更新 vps/tcp-fp-macos-manager.sh 中的内嵌 base64 与 SHA256
  -h, --help       显示帮助
EOF
}

detect_bpf_clang() {
    local candidate
    for candidate in \
        "${CLANG_BIN}" \
        "/opt/homebrew/opt/llvm/bin/clang" \
        "/usr/local/opt/llvm/bin/clang" \
        "$(command -v clang 2>/dev/null || true)"; do
        [ -n "${candidate}" ] && [ -x "${candidate}" ] || continue
        if "${candidate}" --print-targets 2>/dev/null | grep -Eq '^[[:space:]]*bpfel[[:space:]]'; then
            printf '%s\n' "${candidate}"
            return 0
        fi
    done
    return 1
}

compute_sha256() {
    local file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "${file}" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "${file}" | awk '{print $1}'
    else
        printf '[ERROR] 缺少 sha256sum 或 shasum\n' >&2
        return 1
    fi
}

sync_embedded_payload() {
    local obj_file="$1" sha_value="$2" manager_file="$3"
    [ -f "${manager_file}" ] || {
        printf '[ERROR] 未找到管理脚本：%s\n' "${manager_file}" >&2
        return 1
    }
    python3 - "${obj_file}" "${sha_value}" "${manager_file}" <<'PY'
import base64
import gzip
import re
import sys
from pathlib import Path

obj_path = Path(sys.argv[1])
sha_value = sys.argv[2]
mgr_path = Path(sys.argv[3])

gz_bytes = gzip.compress(obj_path.read_bytes(), compresslevel=9, mtime=0)
b64_raw = base64.b64encode(gz_bytes).decode("ascii")
b64_lines = "\n".join(b64_raw[i:i + 76] for i in range(0, len(b64_raw), 76))

text = mgr_path.read_text(encoding="utf-8")

sha_pattern = r'^EMBEDDED_EBPF_OBJ_SHA256="[^"]*"$'
if not re.search(sha_pattern, text, flags=re.MULTILINE):
    raise SystemExit("EMBEDDED_EBPF_OBJ_SHA256 marker not found in manager script")
text = re.sub(sha_pattern, f'EMBEDDED_EBPF_OBJ_SHA256="{sha_value}"', text, count=1, flags=re.MULTILINE)

payload_pattern = (
    r'(# BEGIN EMBEDDED_EBPF_OBJ_GZIP_BASE64\n)'
    r'[\s\S]*?'
    r'(# END EMBEDDED_EBPF_OBJ_GZIP_BASE64)'
)
if not re.search(payload_pattern, text):
    raise SystemExit("EMBEDDED_EBPF_OBJ_GZIP_BASE64 block markers not found in manager script")
text = re.sub(payload_pattern, rf'\1{b64_lines}\n\2', text, count=1)

mgr_path.write_text(text, encoding="utf-8")
PY
}

parse_arguments() {
    SYNC_MANAGER=false
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --clang)
                shift
                if [ "$#" -eq 0 ]; then
                    printf '[ERROR] --clang 缺少参数。\n' >&2
                    return 1
                fi
                CLANG_BIN="$1"
                shift
                ;;
            --sync-manager)
                SYNC_MANAGER=true
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                printf '[ERROR] 未知参数：%s\n' "$1" >&2
                usage
                return 1
                ;;
        esac
    done
}

main() {
    parse_arguments "$@"
    init_paths

    local resolved_clang="" resolved_llvm_strip="" sha256=""
    resolved_clang="$(detect_bpf_clang)" || {
        printf '[ERROR] 未找到支持 bpfel 目标的 clang。macOS 请先运行：brew install llvm\n' >&2
        return 1
    }

    resolved_llvm_strip="$(dirname "${resolved_clang}")/llvm-strip"
    if [ ! -x "${resolved_llvm_strip}" ]; then
        resolved_llvm_strip="$(command -v llvm-strip 2>/dev/null || true)"
    fi

    printf '[i] 使用编译器：%s\n' "${resolved_clang}"
    "${resolved_clang}" --version | head -n 1

    # -target bpfel -mcpu=v2 -g -O2：
    # - bpfel: 小端通用（兼容 x86_64 与 arm64 Linux）
    # - mcpu=v2: 避开 Linux 6.6+ 的 v4 指令，确保 4.19/5.x/6.1/6.12 全版本通过 Verifier
    # - -g: 生成 .BTF，满足 Debian 12 iproute2-6.1 + libbpf 1.1.2 校验
    "${resolved_clang}" \
        -target bpfel \
        -mcpu=v2 \
        -g \
        -O2 \
        -Wall \
        -Wextra \
        -Werror \
        -fno-ident \
        -fdebug-prefix-map="${REPO_ROOT}=." \
        -c "${SRC_FILE}" \
        -o "${OUT_OBJ}"

    if [ -n "${resolved_llvm_strip}" ] && [ -x "${resolved_llvm_strip}" ]; then
        "${resolved_llvm_strip}" -g "${OUT_OBJ}"
    fi

    sha256="$(compute_sha256 "${OUT_OBJ}")"
    printf '%s  %s\n' "${sha256}" "$(basename "${OUT_OBJ}")" > "${OUT_SHA}"

    printf '[OK] 编译成功：%s (%s bytes)\n' "${OUT_OBJ}" "$(wc -c < "${OUT_OBJ}" | tr -d ' ')"
    printf '[OK] SHA256：%s\n' "${sha256}"

    if [ "${SYNC_MANAGER}" = true ]; then
        sync_embedded_payload "${OUT_OBJ}" "${sha256}" "${MANAGER_SCRIPT}"
        printf '[OK] 已同步内嵌字节码与 SHA256 到：%s\n' "${MANAGER_SCRIPT}"
    fi
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]:-}" == "$0" ]]; then
    main "$@"
fi
