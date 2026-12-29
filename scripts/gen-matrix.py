#!/usr/bin/env python3
"""Validate BSP metadata and generate GitHub Actions matrices.

Usage:
    python3 scripts/gen-matrix.py
    python3 scripts/gen-matrix.py --target-board radxa-e20c
    python3 scripts/gen-matrix.py --target-soc rk3528 --all
    TARGET_BOARD=... python3 scripts/gen-matrix.py

When GITHUB_OUTPUT is set, writes compact JSON arrays to:
    kernel_matrix / uboot_matrix / package_matrix
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Any

try:
    import tomllib
except ModuleNotFoundError:  # pragma: no cover
    sys.exit("Python 3.11+ is required (tomllib)")

ROOT = Path(__file__).resolve().parents[1]
STATUSES = {"supported", "testing", "developing"}
PARTITION_TABLES = {"gpt"}
BUILD_ID_RE = re.compile(r"^[0-9]{8}-[0-9A-Za-z]+$")


def _git_short_sha() -> str:
    try:
        out = subprocess.check_output(
            ["git", "-C", str(ROOT), "rev-parse", "--short=8", "HEAD"],
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
        if re.fullmatch(r"[0-9a-fA-F]{4,40}", out):
            return out.lower()
    except (OSError, subprocess.CalledProcessError):
        pass
    return "nogit"


def resolve_kernel_build_id(explicit: str) -> str:
    """kver 唯一化标识：YYYYMMDD-<sha8|nogit>。

    - 显式 --kernel-build-id / KERNEL_BUILD_ID 优先；
    - 否则取 BUILD_DATE（或 UTC 当天）+ GITHUB_SHA 前 8 位（或本地 git HEAD）；
    - 同 kver 重建（含仅配置/模块变化）会得到不同 uname -r，避免 p2 模块目录冲突。
    """
    value = (explicit or os.environ.get("KERNEL_BUILD_ID", "")).strip()
    if not value:
        date = os.environ.get("BUILD_DATE", "").strip()
        if not re.fullmatch(r"[0-9]{8}", date):
            date = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%d")
        gh_sha = os.environ.get("GITHUB_SHA", "").strip()
        if re.fullmatch(r"[0-9a-fA-F]{8,40}", gh_sha):
            sha8 = gh_sha[:8].lower()
        else:
            sha8 = _git_short_sha()
        if sha8 == "unknown":
            sha8 = "nogit"
        value = f"{date}-{sha8}"
    if not BUILD_ID_RE.fullmatch(value):
        raise BspError(
            f"kernel build id 格式无效: {value!r}（期望 YYYYMMDD-<sha8|nogit>）"
        )
    return value


class BspError(RuntimeError):
    pass


def rel(path: Path) -> str:
    return str(path.relative_to(ROOT))


def load_toml(path: Path) -> dict[str, Any]:
    try:
        with path.open("rb") as fh:
            return tomllib.load(fh)
    except FileNotFoundError as exc:
        raise BspError(f"missing file: {path.relative_to(ROOT)}") from exc
    except tomllib.TOMLDecodeError as exc:
        raise BspError(f"invalid TOML: {path.relative_to(ROOT)}: {exc}") from exc


def require(
    mapping: dict[str, Any],
    key: str,
    where: str,
    typ: type | tuple[type, ...] | None = None,
) -> Any:
    if key not in mapping:
        raise BspError(f"{where}: missing required key '{key}'")
    value = mapping[key]
    if typ is not None and not isinstance(value, typ):
        raise BspError(f"{where}: '{key}' must be {typ}, got {type(value).__name__}")
    return value


def resolve_feature(soc_vendor: str, soc: str, name: str) -> Path:
    candidates = [
        ROOT / "kernel" / "features" / soc_vendor / soc / f"{name}.cfg",
        ROOT / "kernel" / "features" / soc_vendor / f"{name}.cfg",
        ROOT / "kernel" / "features" / "common" / f"{name}.cfg",
    ]
    for path in candidates:
        if path.is_file():
            return path
    raise BspError(
        f"feature '{name}' not found for {soc_vendor}/{soc}; looked in: "
        + ", ".join(rel(p) for p in candidates)
    )


def resolve_overlay(soc_vendor: str, soc: str, name: str) -> Path | None:
    path = ROOT / "platforms" / soc_vendor / soc / "overlays" / f"{name}.dtso"
    return path if path.is_file() else None


def resolve_mode(soc_vendor: str, soc: str, mode_name: str, modes: dict[str, Any]) -> dict[str, Any]:
    mode = modes["modes"].get(mode_name)
    if mode is None:
        raise BspError(f"mode '{mode_name}' is not defined in kernel/modes.toml")

    profile = mode.get("profile")
    if profile is not None and not isinstance(profile, str):
        raise BspError(f"mode '{mode_name}': profile must be a string")

    extra_items = mode.get("extra_features", [])
    if not isinstance(extra_items, list) or not all(isinstance(x, str) for x in extra_items):
        raise BspError(f"mode '{mode_name}': extra_features must be an array of strings")

    features = [rel(resolve_feature(soc_vendor, soc, item)) for item in mode.get("features", [])]
    extra_features = [rel(resolve_feature(soc_vendor, soc, item)) for item in extra_items]
    overlays: list[str] = []
    missing: list[str] = []
    for item in mode.get("dts_overlays", []):
        found = resolve_overlay(soc_vendor, soc, item)
        if found is None:
            missing.append(item)
        else:
            overlays.append(rel(found))

    return {
        "features": features,
        "extra_features": extra_features,
        "overlays": overlays,
        "missing_overlays": missing,
        "extra_firmware_files": list(mode.get("extra_firmware_files", [])),
    }


def validate_modes(modes: dict[str, Any]) -> None:
    defined = modes.get("modes", {})
    for name, mode in defined.items():
        variants = mode.get("variants")
        if variants is None:
            continue
        if (
            not isinstance(variants, list)
            or not variants
            or not all(isinstance(item, str) for item in variants)
        ):
            raise BspError(
                f"mode '{name}': variants must be a non-empty array of strings"
            )
        for item in variants:
            if item not in defined:
                raise BspError(
                    f"mode '{name}': variant '{item}' is not defined in kernel/modes.toml"
                )


def board_rel_parts(path: Path) -> tuple[str, str, str, str]:
    parts = path.relative_to(ROOT).parts
    if len(parts) != 7 or parts[0] != "platforms" or parts[3] != "boards" or parts[6] != "board.toml":
        raise BspError(f"unexpected board.toml path: {rel(path)}")
    return parts[1], parts[2], parts[4], parts[5]  # soc_vendor, soc, board_vendor, board


def discover_boards() -> list[tuple[Path, dict[str, Any]]]:
    return [
        (path, load_toml(path))
        for path in sorted((ROOT / "platforms").glob("*/*/boards/*/*/board.toml"))
    ]


def validate_board(
    path: Path,
    data: dict[str, Any],
    versions: dict[str, Any],
    modes: dict[str, Any],
) -> dict[str, Any]:
    soc_vendor, soc, board_vendor, board = board_rel_parts(path)
    board_id = f"{board_vendor}-{board}"
    where = rel(path)

    if require(data, "board", where, str) != board:
        raise BspError(f"{where}: board must equal directory name '{board}'")
    if require(data, "board_vendor", where, str) != board_vendor:
        raise BspError(f"{where}: board_vendor must equal directory name '{board_vendor}'")
    if require(data, "soc_vendor", where, str) != soc_vendor:
        raise BspError(f"{where}: soc_vendor must equal '{soc_vendor}'")
    if require(data, "soc", where, str) != soc:
        raise BspError(f"{where}: soc must equal '{soc}'")

    status = require(data, "status", where, str)
    if status not in STATUSES:
        raise BspError(f"{where}: status must be one of {sorted(STATUSES)}")

    if "maintainer" in data:
        maintainer = data["maintainer"]
        if not isinstance(maintainer, list) or not all(isinstance(x, str) for x in maintainer):
            raise BspError(f"{where}: maintainer must be an array of strings")
    if "introduced" in data and not isinstance(data["introduced"], int):
        raise BspError(f"{where}: introduced must be an integer year")

    # kernel_series 支持单个字符串或数组：数组表示该板默认同时构建多个
    # 内核系列（如 nanopi-r3s 的 6.18 + 7.3），--target-series 只作为过滤。
    series_raw = require(data, "kernel_series", where, (str, list))
    if isinstance(series_raw, str):
        series_list = [series_raw]
    else:
        if not series_raw or not all(isinstance(item, str) for item in series_raw):
            raise BspError(f"{where}: kernel_series must be a string or a non-empty array of strings")
        series_list = list(dict.fromkeys(series_raw))
    for series in series_list:
        if series not in versions.get("series", {}):
            raise BspError(f"{where}: kernel_series '{series}' is not in kernel/versions.toml")

    board_modes = require(data, "modes", where, list)
    if not board_modes:
        raise BspError(f"{where}: modes must not be empty")
    for mode_name in board_modes:
        if mode_name not in modes.get("modes", {}):
            raise BspError(f"{where}: mode '{mode_name}' is not in kernel/modes.toml")

    uboot = require(data, "uboot", where, dict)
    require(uboot, "tag", f"{where} [uboot]", str)
    require(uboot, "defconfig", f"{where} [uboot]", str)
    require(uboot, "min_size_bytes", f"{where} [uboot]", int)
    if soc_vendor == "rockchip":
        require(uboot, "rkbin_tpl_glob", f"{where} [uboot]", str)
        require(uboot, "rkbin_bl31_glob", f"{where} [uboot]", str)

    kernel = require(data, "kernel", where, dict)
    require(kernel, "dtb_target", f"{where} [kernel]", str)
    require(kernel, "dtb_output_name", f"{where} [kernel]", str)

    kernel_group = kernel.get("kernel_group", board_id)
    if not isinstance(kernel_group, str) or not re.fullmatch(r"[a-z0-9][a-z0-9-]*", kernel_group):
        raise BspError(
            f"{where}: kernel.kernel_group must be a lowercase slug "
            f"(letters/digits/hyphen), got {kernel_group!r}"
        )

    resolved_board_overlays: list[str] = []
    for item in kernel.get("board_dts_overlays", []):
        candidates = [
            path.parent / item,
            path.parent / "overlays" / item,
            path.parent / "overlays" / f"{item}.dtso",
        ]
        found = next((candidate for candidate in candidates if candidate.is_file()), None)
        if found is None:
            raise BspError(f"{where}: board overlay not found: {item}")
        resolved_board_overlays.append(rel(found))

    for item in kernel.get("firmware_files", []):
        if not isinstance(item, str):
            raise BspError(f"{where}: firmware_files entries must be strings")

    console = require(data, "console", where, dict)
    require(console, "device", f"{where} [console]", str)
    require(console, "baudrate", f"{where} [console]", int)

    image = require(data, "image", where, dict)
    partition_table = image.get("partition_table", "gpt")
    if partition_table not in PARTITION_TABLES:
        raise BspError(f"{where}: image.partition_table '{partition_table}' is not supported")
    require(image, "bootloader_file", f"{where} [image]", str)
    require(image, "bootloader_seek_sectors", f"{where} [image]", int)
    require(image, "first_part_start_mib", f"{where} [image]", int)

    resolved_modes = {
        mode_name: resolve_mode(soc_vendor, soc, mode_name, modes)
        for mode_name in board_modes
    }

    return {
        "board_id": board_id,
        "board": board,
        "board_vendor": board_vendor,
        "board_model": data.get("board_model", board),
        "status": status,
        "soc_vendor": soc_vendor,
        "soc": soc,
        "kernel_series": series_list,
        "kernel_group": kernel_group,
        "modes": board_modes,
        "uboot": uboot,
        "kernel": kernel,
        "console": console,
        "image": image,
        "resolved_modes": resolved_modes,
        "resolved_board_overlays": resolved_board_overlays,
        "path": str(path.parent.relative_to(ROOT)),
    }


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target-board", default=os.environ.get("TARGET_BOARD", ""))
    parser.add_argument("--target-soc", default=os.environ.get("TARGET_SOC", ""))
    parser.add_argument("--target-series", default=os.environ.get("TARGET_SERIES", ""))
    parser.add_argument("--target-mode", default=os.environ.get("TARGET_MODE", ""))
    parser.add_argument(
        "--override-series-tags",
        default=os.environ.get("OVERRIDE_SERIES_TAGS", ""),
        help='按系列覆盖内核 tag（JSON，如 {"6.18":"v6.18.68","7.3":"v7.3.9"}）',
    )
    parser.add_argument(
        "--all",
        action="store_true",
        default=os.environ.get("INCLUDE_ALL", "").lower() in {"1", "true", "yes"},
        help="Include testing/developing boards even without explicit filters",
    )
    parser.add_argument(
        "--kernel-build-id",
        default=os.environ.get("KERNEL_BUILD_ID", ""),
        help="kver 唯一化标识（YYYYMMDD-<sha8>；默认 BUILD_DATE/GITHUB_SHA 或 git HEAD）",
    )
    parser.add_argument("--quiet", action="store_true")
    return parser.parse_args()


def main() -> int:
    args = parse_args()

    versions = load_toml(ROOT / "kernel" / "versions.toml")
    modes = load_toml(ROOT / "kernel" / "modes.toml")
    uboot_versions = load_toml(ROOT / "uboot" / "versions.toml")
    validate_modes(modes)

    override_kernel_tag = os.environ.get("OVERRIDE_KERNEL_TAG", "").strip()
    if override_kernel_tag:
        for series_meta in versions.get("series", {}).values():
            series_meta["tag"] = override_kernel_tag
    # 按系列覆盖（优先于上面的全局 override），供 LLVM 工作流按
    # kernel.org 探测结果同时构建多个系列。
    if args.override_series_tags.strip():
        try:
            series_tags = json.loads(args.override_series_tags)
        except json.JSONDecodeError as exc:
            raise BspError(f"override-series-tags 不是合法 JSON: {exc}") from exc
        if not isinstance(series_tags, dict):
            raise BspError("override-series-tags 必须是 JSON 对象")
        for series, tag in series_tags.items():
            if series not in versions.get("series", {}):
                raise BspError(f"override-series-tags: 未知内核系列 '{series}'")
            if not isinstance(tag, str) or not tag:
                raise BspError(f"override-series-tags: 系列 '{series}' 的 tag 必须是非空字符串")
            versions["series"][series]["tag"] = tag
    override_uboot_tag = os.environ.get("OVERRIDE_UBOOT_TAG", "").strip()

    # 工具链维度（LLVM 工作流同时构建 gcc/llvm）。只记录到
    # BOARD_META / 产物名，不进入 uname -r。
    kernel_toolchain = os.environ.get("KERNEL_TOOLCHAIN", "").strip()
    if kernel_toolchain and kernel_toolchain not in {"gcc", "llvm"}:
        raise BspError(f"KERNEL_TOOLCHAIN 必须是 gcc / llvm（当前 '{kernel_toolchain}'）")

    kernel_build_id = resolve_kernel_build_id(args.kernel_build_id)

    if args.target_series and args.target_series not in versions.get("series", {}):
        raise BspError(f"unknown target series: {args.target_series}")
    if args.target_mode and args.target_mode not in modes.get("modes", {}):
        raise BspError(f"unknown target mode: {args.target_mode}")

    validated = [
        validate_board(path, data, versions, modes)
        for path, data in discover_boards()
    ]

    ids = [board["board_id"] for board in validated]
    if len(ids) != len(set(ids)):
        raise BspError("duplicate BOARD_ID detected")

    if args.target_board:
        if not any(board["board_id"] == args.target_board or board["board"] == args.target_board for board in validated):
            raise BspError(f"target board not found: {args.target_board}")

    explicit_filter = any(
        [args.target_board, args.target_soc, args.target_series, args.target_mode, args.all]
    )

    selected: list[dict[str, Any]] = []
    for board in validated:
        if args.target_board and args.target_board not in (board["board_id"], board["board"]):
            continue
        if args.target_soc and args.target_soc != board["soc"]:
            continue
        if args.target_series and args.target_series not in board["kernel_series"]:
            continue
        if not explicit_filter and board["status"] != "supported":
            continue
        selected.append(board)

    def expand_variants(mode_name: str) -> list[str]:
        return list(modes["modes"][mode_name].get("variants", [mode_name]))

    def declared_modes(board: dict[str, Any]) -> list[str]:
        result: list[str] = []
        for mode_name in board["modes"]:
            for variant in expand_variants(mode_name):
                if variant not in result:
                    result.append(variant)
        return result

    def build_modes(board: dict[str, Any]) -> list[str]:
        declared = declared_modes(board)
        if not args.target_mode:
            return declared
        # --target-mode 只能在板卡声明的模式内过滤，不能凭空构建别的模式。
        return [variant for variant in expand_variants(args.target_mode) if variant in declared]

    kernel_groups: dict[tuple[str, str, str, str], dict[str, Any]] = {}
    uboot_entries: dict[str, dict[str, Any]] = {}
    package_entries: dict[tuple[str, str, str], dict[str, Any]] = {}

    for board in selected:
        sv, soc = board["soc_vendor"], board["soc"]
        board_series = board["kernel_series"]
        if args.target_series:
            board_series = [s for s in board_series if s == args.target_series]
        board_build_modes = build_modes(board)
        if not board_build_modes:
            # target_mode 与板卡声明不符：该板卡本次不构建
            continue
        # 单模式板卡不再把 mode 写进 uname：<ver>-<board_id>。
        # 多模式板卡保留 -<mode>，避免两种模式的内核/模块目录重名。
        # 按板卡声明的全部模式判断，不受 TARGET_MODE 过滤影响。
        multi_mode = len(declared_modes(board)) > 1
        uboot_entries[board["board_id"]] = {
            "board_id": board["board_id"],
            "board": board["board"],
            "board_vendor": board["board_vendor"],
            "soc_vendor": sv,
            "soc": soc,
            "tag": override_uboot_tag or board["uboot"]["tag"],
            "repo": board["uboot"].get("repo", uboot_versions["uboot"]["repo"]),
            "defconfig": board["uboot"]["defconfig"],
            "uboot_cfg": f"{board['path']}/uboot.cfg",
            "rkbin_tpl_glob": board["uboot"].get("rkbin_tpl_glob", ""),
            "rkbin_bl31_glob": board["uboot"].get("rkbin_bl31_glob", ""),
            "rkbin_repo": uboot_versions["rkbin"]["repo"],
            "rkbin_commit": uboot_versions["rkbin"]["commit"],
            "min_size_bytes": board["uboot"]["min_size_bytes"],
        }

        for series, mode_name in [
            (series, mode_name)
            for series in board_series
            for mode_name in board_build_modes
        ]:
            kernel_version = versions["series"][series]
            mode_suffix = f"-{mode_name}" if multi_mode else ""
            resolved = board["resolved_modes"].get(mode_name)
            if resolved is None:
                resolved = resolve_mode(sv, soc, mode_name, modes)

            key = (sv, soc, series, mode_name, board["kernel_group"])
            mode_meta = modes["modes"].get(mode_name, {})
            profile_name = mode_meta.get("profile", mode_name)
            profile_dir = ROOT / "kernel" / "profiles" / sv / soc / series / profile_name
            profile_fragments = (
                [rel(path) for path in sorted(profile_dir.glob("*.cfg"))]
                if profile_dir.is_dir()
                else []
            )
            if mode_meta.get("profile") and not profile_fragments:
                raise BspError(
                    f"mode '{mode_name}' references profile '{profile_name}', "
                    f"but {rel(profile_dir)} has no *.cfg"
                )
            group = kernel_groups.setdefault(
                key,
                {
                    "soc_vendor": sv,
                    "soc": soc,
                    "series": series,
                    "mode": mode_name,
                    "kernel_group": board["kernel_group"],
                    "kernel_group_id": f"{sv}-{soc}-{series}-{mode_name}-{board['kernel_group']}",
                    "localversion": f"-{board['kernel_group']}{mode_suffix}-{kernel_build_id}",
                    "build_id": kernel_build_id,
                    "kernel_tag": kernel_version["tag"],
                    "kernel_repo": kernel_version["repo"],
                    "base": "allnoconfig" if profile_fragments else "defconfig",
                    "profile_fragments": profile_fragments,
                    "soc_cfg": f"platforms/{sv}/{soc}/kernel.cfg",
                    "series_extra": f"kernel/series/{series}/extra.cfg",
                    "features": [] if profile_fragments else resolved["features"],
                    "extra_features": resolved["extra_features"],
                    "overlays": resolved["overlays"],
                    "missing_overlays": resolved["missing_overlays"],
                    "boards": [],
                    "board_cfgs": [],
                    "dtb_targets": [],
                },
            )
            group["boards"].append(board["board_id"])
            group["board_cfgs"].append(f"{board['path']}/kernel.cfg")
            group["dtb_targets"].append(board["kernel"]["dtb_target"])

            package_entries[(board["board_id"], series, mode_name)] = {
                "board_id": board["board_id"],
                "board": board["board"],
                "board_vendor": board["board_vendor"],
                "board_model": board["board_model"],
                "status": board["status"],
                "soc_vendor": sv,
                "soc": soc,
                "series": series,
                "mode": mode_name,
                "kernel_group": f"{sv}-{soc}-{series}-{mode_name}-{board['kernel_group']}",
                "kernel_localversion": f"-{board['kernel_group']}{mode_suffix}-{kernel_build_id}",
                "kernel_build_id": kernel_build_id,
                "kernel_tag": kernel_version["tag"],
                "kernel_version": kernel_version["tag"].lstrip("v"),
                "kernel_release": (
                    f"{kernel_version['tag'].lstrip('v')}-{board['kernel_group']}{mode_suffix}"
                    f"-{kernel_build_id}"
                ),
                "kernel_toolchain": kernel_toolchain,
                "uboot_tag": override_uboot_tag or board["uboot"]["tag"],
                "board_dir": board["path"],
                "dtb_target": board["kernel"]["dtb_target"],
                "dtb_output_name": board["kernel"]["dtb_output_name"],
                "mode_overlays": resolved["overlays"],
                "board_overlays": board["resolved_board_overlays"],
                "firmware_files": sorted(
                    set(board["kernel"].get("firmware_files", []))
                    | set(resolved.get("extra_firmware_files", []))
                ),
                "console_device": board["console"]["device"],
                "console_baudrate": board["console"]["baudrate"],
                "partition_table": board["image"].get("partition_table", "gpt"),
                "bootloader_file": board["image"]["bootloader_file"],
                "bootloader_seek_sectors": board["image"]["bootloader_seek_sectors"],
                "first_part_start_mib": board["image"]["first_part_start_mib"],
            }

    kernel_matrix = []
    for group in kernel_groups.values():
        for field in ("boards", "board_cfgs", "dtb_targets", "overlays", "missing_overlays"):
            group[field] = sorted(set(group[field]))
        kernel_matrix.append(group)
    kernel_matrix.sort(
        key=lambda item: (
            item["soc_vendor"],
            item["soc"],
            item["series"],
            item["mode"],
            item["kernel_group"],
        )
    )

    uboot_matrix = sorted(uboot_entries.values(), key=lambda item: item["board_id"])
    package_matrix = sorted(
        package_entries.values(),
        key=lambda item: (item["board_id"], item["series"], item["mode"]),
    )

    result = {
        # 一个板卡声明多个内核系列时展开为多个 board job（每系列一个），
        # 这样 GitHub Actions 的矩阵、源码缓存与 ccache 都按系列隔离。
        "boards": sorted(
            [
                {
                    "board_id": board["board_id"],
                    "board": board["board"],
                    "board_vendor": board["board_vendor"],
                    "soc_vendor": board["soc_vendor"],
                    "soc": board["soc"],
                    "series": series,
                    "status": board["status"],
                    "modes": board["modes"],
                    "build_modes": build_modes(board),
                    "kernel_tag": versions["series"][series]["tag"],
                    "kernel_repo": versions["series"][series]["repo"],
                    "uboot_tag": override_uboot_tag or board["uboot"]["tag"],
                    "uboot_repo": board["uboot"].get("repo", uboot_versions["uboot"]["repo"]),
                    "rkbin_commit": uboot_versions["rkbin"]["commit"],
                }
                for board in selected
                if build_modes(board)
                for series in (
                    [s for s in board["kernel_series"] if s == args.target_series]
                    if args.target_series
                    else board["kernel_series"]
                )
            ],
            key=lambda item: (item["board_id"], item["series"]),
        ),
        "kernel": kernel_matrix,
        "uboot": uboot_matrix,
        "package": package_matrix,
    }

    if not args.quiet:
        print(json.dumps(result, indent=2))

    if github_output := os.environ.get("GITHUB_OUTPUT"):
        # 矩阵里只放标量，避免 actions 对嵌套数组的处理差异。
        board_jobs = [
            {k: v for k, v in board.items() if k not in ("modes", "build_modes")}
            for board in result["boards"]
        ]
        with open(github_output, "a", encoding="utf-8") as fh:
            for key, value in (
                ("board_matrix", board_jobs),
                ("kernel_matrix", kernel_matrix),
                ("uboot_matrix", uboot_matrix),
                ("package_matrix", package_matrix),
            ):
                fh.write(f"{key}={json.dumps(value, separators=(',', ':'))}\n")

    print(
        f"validated {len(validated)} board(s); selected {len(selected)}; "
        f"kernel groups={len(kernel_matrix)}, uboot={len(uboot_matrix)}, packages={len(package_matrix)}",
        file=sys.stderr,
    )
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except BspError as exc:
        print(f"error: {exc}", file=sys.stderr)
        raise SystemExit(2)
