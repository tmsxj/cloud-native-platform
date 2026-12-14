# 实战案例 03：SSH 弱算法核查与加固 —— 从"主机安全扫描报加密漏洞"说起

> **场景**：ns 云服务器（OpenSSH 9.6p1 / Ubuntu 24.04）｜2026-11-27
> **性质**：个人自托管服务安全加固实战（非生产环境经历）
> **一句话**：用户担心"主机安全扫描报 SSH 密码算法漏洞"，直接读 sshd 生效配置实测——老漏洞全无，只有 hmac-sha1 残留 + cloud-init 偷偷开了密码登录，两行配置修掉。

## 一、背景与思路

用户提到上班时主机安全扫描报过 SSH 密码算法漏洞，想知道自己服务器有没有。

**不要靠印象或版本猜**——SSH 弱算法问题直接读 sshd 的实际生效配置就能判断。扫描器常报三类：

1. SSH-2 的 `ssh-rsa`（RSA + SHA-1 签名）
2. CBC 模式加密（`aes128-cbc` 等）
3. 弱 MAC（`hmac-md5`、`hmac-sha1`、96 位截断等）

## 二、实测结果：新系统默认已经很干净

用 `sshd -T` 读**实际生效配置**（注意不是 `sshd_config` 文件——文件写了什么不一定生效）：

| 类别 | ns 实际情况 | 判断 |
|---|---|---|
| Ciphers | `chacha20-poly1305@openssh.com`, `aes*-ctr`, `aes*-gcm` | ✅ 无 CBC、无 arcfour |
| KexAlgorithms | `sntrup761x25519`（抗量子）、`curve25519`、DH group14+ | ✅ 无 group1/sha1 |
| HostKeyAlgorithms | `ssh-ed25519`, `ecdsa`, `rsa-sha2-256/512` | ✅ **无 `ssh-rsa`** |
| MACs | umac, hmac-sha2-256/512, **hmac-sha1, hmac-sha1-etm** | ⚠️ **唯一命中项** |

OpenSSH 9.6 + Ubuntu 24.04 默认就把前三类全干掉了，只剩 MAC 列表里的 hmac-sha1——这正是"SSH 密码算法漏洞"扫描项能命中的地方。

## 三、意外发现：配置矛盾

`sshd_config` 主文件写了 `PasswordAuthentication no`，但 `sshd -T` 显示实际生效是 **yes**。

追查发现腾讯云初始化塞了个 `/etc/ssh/sshd_config.d/50-cloud-init.conf`，内容是 `PasswordAuthentication yes`。**这就是云镜类产品报"弱口令风险"的前提条件**——密码登录开着，攻击者才有爆破入口。

## 四、修复（两行配置 + 平滑生效）

新建 `/etc/ssh/sshd_config.d/10-hardening.conf`：

```
PasswordAuthentication no
MACs umac-128-etm@openssh.com,hmac-sha2-256-etm@openssh.com,hmac-sha2-512-etm@openssh.com,umac-128@openssh.com,hmac-sha2-256,hmac-sha2-512
```

**两个必须知道的坑**（我第一次就踩了）：

1. **sshd_config.d 的 Include 是"先读到的生效"**：cloud-init 的文件叫 `50-`，加固文件必须用**更小的序号 `10-`** 才能压过它。用 `60-` 会被忽略。
2. **sshd_config 里 MACs 不支持 `-` 剔除语法**（`-hmac-sha1` 是客户端 ssh_config 的语法），服务端必须写**显式白名单**。第一次用 `-hmac-sha1` 写法，`sshd -T` 里 sha1 依然存在。

## 五、验证（三层确认）

```bash
sudo sshd -t                       # ① 语法检查
sudo sshd -T | grep -iE '^(passwordauthentication|macs)'  # ② 生效值
sudo systemctl reload ssh          # ③ 平滑生效（reload 不断开现有连接）
```

reload 后立即用全新连接实测：
- publickey 认证成功
- 协商出 `chacha20-poly1305@openssh.com`（AEAD 加密，MAC implicit——连独立 MAC 都不需要，最强组合）

**全程不断线**：`reload` 而非 `restart`，现有会话不受影响。

## 六、经验沉淀

1. **判断弱算法读 `sshd -T`，不读配置文件**——Include 覆盖、条件块都可能让"写的"和"生效的"不一致。
2. **云服务器要检查 `sshd_config.d/`**：厂商 cloud-init 会在你不知情时打开密码登录。
3. **新系统默认算法已经很强**：别照着老教程无脑加固，先用 `sshd -T` 看清楚到底有没有问题，避免过度配置。
4. **Include 目录的序号就是优先级**（先读到先生效），加固文件要用更小序号压过厂商默认。
5. **服务端 MACs 用显式白名单**，不要用 `-` 剔除（那是客户端语法）。
6. **reload 而非 restart**：SSH 加固不该把自己锁在外面，平滑生效 + 立刻用新连接验证。

## 七、遗留

sshd 同时监听 22 和 22022 两个端口（平时用 22022）。22 端口若未被腾讯云防火墙挡住，公网爆破机器人仍可摸到（密码登录已关，爆破无意义，但收掉更干净）。

---

*回滚：删除 `/etc/ssh/sshd_config.d/10-hardening.conf` 后 reload 即可。*
