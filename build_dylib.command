#!/bin/bash
# macOS 下双击这个文件即可编译（等价于在终端跑 build_dylib.sh）
cd "$(dirname "$0")"
bash ./build_dylib.sh
echo ""
echo "=========================================="
echo " 编译结束。按回车键关闭窗口。"
echo "=========================================="
read
