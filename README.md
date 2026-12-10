# MoonCDB

MoonCDB 用于构建、验证、安全发布和查询 DJB CDB32 数据库。键和值均为字节序列，同一个键可以保留多个值，记录可按文件中的顺序导出。核心 MoonBit 库支持 `native`、`js` 和 `wasm-gc` 后端，原生文件适配器和 CLI 支持 Windows 与 Linux。

[English README](README.mbt.md)

## 从源码安装

使用 MoonBit 工具链和当前平台的 C 工具链。在源码目录或解压后的 0.2.0 模块目录中运行以下命令。

```sh
moon install ./cmd/mooncdb --bin ./_build/bin
```

将 `_build/bin` 加入 PATH，或使用可执行文件的完整路径。Windows 下安装的可执行文件名为 `mooncdb.exe`。

## 构建、验证、发布与查询

`cdbmake` 以十进制记录键和值的字节长度，并用一个空行结束数据流。0.2.0 同时支持二进制安全的 JSONL 记录（`--format jsonl`）、有界分桶大表构建、全库一致性验证、桶与探测统计、有序批量查询以及验证后安全发布。

```sh
printf '+10,2:domain/tcp->53\n\n' > services.cdbmake
mooncdb build --input services.cdbmake --output services.cdb
mooncdb verify services.cdb --json
mooncdb stats services.cdb --json
mooncdb get services.cdb --key-hex 646f6d61696e2f746370
mooncdb get services.cdb --key-hex 646f6d61696e2f746370 --all
mooncdb batch services.cdb --format jsonl < queries.jsonl
mooncdb dump services.cdb --output services-export.cdbmake
mooncdb publish --input services.cdbmake --output services.cdb --json
```

`get` 以原始字节输出第一个匹配的值。使用 `--all` 时，命令按探测顺序为每个匹配项输出一条 cdbmake 记录，并以空行结束。十六进制键支持大小写，空字符串表示空键。

省略 `--input` 或将其设为 `-` 时，`build`、`batch` 和 `publish` 从标准输入读取。省略 `--output` 或将其设为 `-` 时，`dump` 和 `batch` 写到标准输出。`build` 指定输出文件时以独占方式创建，若目标已存在则退出并报错；需要替换已有快照时使用 `publish`。

| 退出码 | 含义                                                    |
| ------ | ------------------------------------------------------- |
| 0      | 操作完成或查询命中                                      |
| 1      | `get` 查询未命中，标准输出为空                          |
| 2      | 参数、I/O、数据格式或资源限制错误（既有目标文件保持不变） |
| 3      | `publish` 已完成替换（新快照可能已可见），但提交后目录同步失败 |

流式输出可能在后续操作报错前已写出部分记录。使用完整导出结果前，请检查退出码。

## 在 MoonBit 中使用

在 `moon.pkg` 中导入 `Ag108/MoonCDB`。读取器、全库验证和有界分桶构建核心支持 `native`、`js` 和 `wasm-gc`。

```moonbit
///|
test "readme lookup" {
  let records : Array[@MoonCDB.Record] = [{ key: b"domain/tcp", value: b"53", }]
  let bytes = @MoonCDB.build_bytes(records.iter())
  let reader = @MoonCDB.Reader::from_bytes(bytes)
  assert_eq(reader.get(b"domain/tcp"[:]), Some(b"53"))
  assert_eq(@MoonCDB.verify_bytes(bytes).records, 1)
}
```

[API 指南](docs/API.md) · [CDB32 布局与限制](docs/FORMAT.md) · [安全发布与持久性](docs/PUBLISH.md)

## 运行示例

使用 `moon build --release --target native` 构建原生可执行文件。将下方命令中的 `CLI` 和 `READ_COUNTER` 替换为 MoonBit 打印的对应可执行文件路径。Python 示例需要 Python 3.12 或更新版本。TinyCDB 在 Linux 上可用 GCC 或 Clang 编译，在 Windows 上可用 MinGW GCC 编译。

| 示例                 | 运行方式                                                                                               |
| -------------------- | ------------------------------------------------------------------------------------------------------ |
| 1. 内存查询          | 在 `examples/memory_lookup` 中运行 `moon run --target js .`、`--target wasm-gc .` 或 `--target native .` |
| 2. 二进制往返        | `python examples/binary_roundtrip.py CLI`                                                              |
| 3. 重复键与哈希碰撞  | `python examples/repeated_and_colliding_keys.py CLI`                                                   |
| 4. TinyCDB 双向互操作 | `python examples/tinycdb_both_ways.py CLI`                                                             |
| 5. IANA 服务注册表   | `python examples/service_registry.py demo CLI READ_COUNTER`                                            |
| 6. 有界分桶大表构建  | `python examples/spooled_large_build.py CLI`                                                           |
| 7. 全库验证与统计    | `python examples/full_verify_and_stats.py CLI`                                                         |
| 8. JSONL 与批量查询  | `python examples/batch_query_jsonl.py CLI`                                                             |
| 9. 验证后安全发布    | `python examples/safe_publish_snapshot.py CLI`                                                         |
| 10. 外部消费者互操作 | `python examples/external_consumer_interop.py CLI`                                                     |

基准脚本：`python examples/offset_benchmark.py CLI READ_COUNTER`（100,000 条按偏移读取统计）与 `python examples/million_benchmark.py CLI`（1,000,000 条、>256 MiB 有界构建与峰值 RSS 对照）。

## 项目检查

```sh
moon fmt --check
moon check --target native --warn-list +73 --deny-warn --no-mbti
moon check --target js --deny-warn --no-mbti
moon check --target wasm-gc --deny-warn --no-mbti
moon test --target native
moon test --target js
moon test --target wasm-gc
moon info --target native
python tests/cli_test.py CLI
python tests/package_test.py
```

第三方数据来源与许可见 [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES)。MoonCDB 采用 [Apache-2.0 许可证](LICENSE)。
