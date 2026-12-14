#!/usr/bin/env bash
# 在本机一键：创建 GitHub 仓库 -> 推送源码 -> 触发 Actions 编译 IPA。
# 前置条件：本机已安装 git 和 gh，且 gh 已登录（gh auth login，需 repo 权限）。
# 用法：把 Filee-iOS 目录解压到本机，进入该目录运行：bash 推送并编译.sh
set -euo pipefail

REPO_NAME="filee-ios"
REPO_VISIBILITY="public"   # 改成 private 则创建私有仓库

echo "==> 检查工具"
command -v git >/dev/null || { echo "缺少 git"; exit 1; }
command -v gh >/dev/null  || { echo "缺少 gh，请先安装：https://cli.github.com"; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "请先运行 gh auth login 登录 GitHub"; exit 1; }
USER=$(gh api user -q .login)
echo "当前 GitHub 用户：$USER"

echo "==> 创建仓库（若已存在会复用）"
if gh repo view "$USER/$REPO_NAME" >/dev/null 2>&1; then
  echo "仓库 $USER/$REPO_NAME 已存在，复用它"
else
  gh repo create "$REPO_NAME" --"$REPO_VISIBILITY" --source=. --remote=origin --push \
    || { echo "创建失败，检查 gh 是否有 repo 权限：gh auth refresh -s repo"; exit 1; }
fi

echo "==> 初始化并推送源码"
git init -q 2>/dev/null || true
git config user.name  "$USER"
git config user.email "$USER@users.noreply.github.com"
git add -A
git commit -m "Filee iOS: 离线文件转换器（Office/PDF/图片/音视频）" || echo "无新改动"
if ! git remote get-url origin >/dev/null 2>&1; then
  git remote add origin "https://github.com/$USER/$REPO_NAME.git"
fi
git branch -M main
git push -u origin main

echo "==> 触发云端编译"
gh workflow run "build-ipa.yml" --repo "$USER/$REPO_NAME" \
  && echo "已触发构建" \
  || echo "需用 push tag 触发：git tag v1.0 && git push origin v1.0"

echo ""
echo "==> 查看构建进度"
echo "    gh run watch --repo $USER/$REPO_NAME"
echo "    或打开： https://github.com/$USER/$REPO_NAME/actions"
echo ""
echo "构建完成后，在 Actions 运行页面底部 Artifacts 下载 Filee-ipa，"
echo "解压得到 Filee.ipa，再用 Sideloadly/AltStore 以个人 Apple ID 自签安装。"
