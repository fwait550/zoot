# Zoot 发布流程

日常开发在 `dev` 上进行。准备发布时，在 `dev` 上递增 `build.zig.zon` 的 `.version`，使用 `主版本.次版本.补丁版本` 格式。构建会将这个版本号用于 `zoot --version`、`TERM_PROGRAM_VERSION` 和终端版本查询。

1. 运行 `zig fmt --check build.zig build.zig.zon src/*.zig`、`zig build test` 和 `zig build --release=fast`，确认 `zig-out/bin/zoot --version` 正确。
2. 提交版本变更并推送 `dev`。确认发布内容后，将 `dev` 合入 `main` 并推送 `main`。
3. GitHub Actions 比较 `main` 推送前后的版本号。仅当 `fwait550` 推送了更高版本且对应标签尚不存在时，工作流才会测试并构建 Linux x86-64 包。请让工作流创建 `v<版本号>` 标签，提前手动打标签会跳过发布。
4. 在 GitHub Releases 核对标签、压缩包和 `.sha256` 文件。发布后继续在 `dev` 开发。
