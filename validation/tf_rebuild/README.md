# TF 启动链重建记录

这里保留 12 月 6 日 ARM FSBL/交接程序构建脚本与离线核验脚本。它们使用本机绝对路径，属于历史复现记录；先查看脚本参数和本机目录，不要直接执行旧卡写入流程。

当前通用 BOOT.BIN 封装、检查入口仍为仓库 `tools/pack_boot.ps1`、`tools/verify_boot_image.py`。报告见 `reports/scope_followup_20261209/tf_rebuild/`。位流、BOOT.BIN、FSBL ELF 与 Vitis BSP 均只保留在 D 盘归档，不重复入库。
