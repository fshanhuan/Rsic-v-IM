# 接地零点检测

先用 `build_zero.ps1 -BuildRoot D:\scope_zero_new` 独立构建；再执行 `python validation/zero_ground/run_zero_xsim.py D:\scope_zero_new` 运行七个完整 CPU 用例。可用 `VIVADO_BIN` 指定工具目录。`verify_zero.py` 参数依次为构建目录、与 FSBL 对应的 ps7_init.c；它需要位流、XSA 和七项仿真结果，不是单元测试入口。

256 点预热、256 点检查窗口、连续四次满足：12 位码均值 ≤16、最大值 ≤64、跨度 ≤48。正常、阈值边界、错误模式、溢出、均值超限、尖峰、跨度超限七类仿真通过；超时分支未单独覆盖。

`使用说明.md` 保留制包时的历史状态；截至 2026-12-09，用户已反馈接地零点实板测试通过，未取得自动化原始电压测量记录。非零模拟输入精度尚未验证。
