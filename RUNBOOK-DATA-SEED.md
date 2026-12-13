# 拿到 iOS 26 的 Data 种子（三条路，按成本排序）

> 目标产物：`Data.img`（1 GB APFS）+ `seed.json`，放到
> `/root/workspace/unixnu-port/Pagani/.cache/firmware/`，然后重新打包 `boot.img`。

## 为什么必须要 macOS

| 步骤 | 只有 macOS 能做的原因 |
| --- | --- |
| 解密 `*.dmg.aea` | Apple 的 `aea` 工具（Linux 有第三方实现，但链路不稳） |
| 创建可写 APFS 卷 | Linux 的 APFS 支持是**只读**的（apfs-fuse / apfsprogs），写不了 |
| 保留属主写文件 | 需要 APFS 写 + `chown`（服务账号 `_windowserver` 等） |

结论：**Data 种子的生成绕不开 macOS**，但只需 10~20 分钟。

---

## 路线 A：GitHub macOS runner（0 元，已配好）

仓库里已有 `.github/workflows/data-seed.yml`，手动触发即可：

```
GitHub → Actions → Data Seed (macOS) → Run workflow
```

- 优点：免费、不用注册新账号
- 缺点：免费池排队不可控（实测 20~40 分钟，甚至被取消）
- 建议：**凌晨/上午提交**，成功率更高

---

## 路线 B：租小时级云 Mac（1~2 元）

| 平台 | 价格 | 说明 |
| --- | --- | --- |
| Scaleway Apple Silicon | €0.10/h | 欧洲，注册门槛低 |
| MacStadium | $0.15~0.30/h | 需企业审核 |
| 青椒云（国内） | 3~8 元/h | 注册即开，国内延迟低 |

开一台后，把这段粘进去（**一条命令搞定**）：

```bash
curl -O https://raw.githubusercontent.com/do18855something/ios26-13t/main/make-data-seed.sh
bash make-data-seed.sh
```

跑完得到 `data-seed/Data.img` + `seed.json`，然后 scp 回手机。

---

## 路线 C：借一台 Mac（0 元，最快）

任何 macOS 12+ 的机器（同事的 MacBook、打印店、手机维修店都行），只要能开终端：

```bash
bash make-data-seed.sh
```

15 分钟内出结果。

---

## 拿到之后我做什么

1. 把两个文件放进 `.cache/firmware/`
2. 重新打开 `OWNER_*` 开关族（`DATA_MOUNT`、`CACHE_MOUNT`、`CACHE_STARTUP`、`BOOT_MANIFEST`、`ROOT_AUDIT`、`ROOT_TRUST`）
3. 打包时带 `--data-ramdisk Data.img`
4. 产出新的 `boot.img` → 这次能进系统桌面

## 如果 aea 解密失败

`aea decrypt` 报密钥错误时，说明 SystemOS 是**个性化加密**（需要设备 ECID + TSS 票），此时任何 Mac 都解不了，只能：

- 用真机（iPad 7,1 / 同芯片机型）导出 Data 分区
- 或找已经跑通 UniXNU 的人要一份同版本 `Data.img`
