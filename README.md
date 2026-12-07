# MoonCDB

MoonCDB 用于构建和查询 DJB CDB32 数据库。键和值均为字节序列，同一个键可以保留多个值，记录可按文件中的顺序导出。MoonBit 库支持 native 和 JavaScript 后端，原生文件适配器和 CLI 支持 Windows 与 Linux。

[English README](README.mbt.md)

## 从源码安装

使用 MoonBit `0.10.20+65efd5b93` 和当前平台的 C 工具链。在源码目录或解压后的 0.1.0 模块目录中运行以下命令。

```sh
moon install ./cmd/mooncdb --bin ./_build/bin
```

将 `_build/bin` 加入 PATH，或使用可执行文件的完整路径。Windows 下安装的可执行文件名为 `mooncdb.exe`。

## 构建、查询与导出

cdbmake 以十进制记录键和值的字节长度，并用一个空行结束数据流。下面用 Bash 创建一条记录，再构建、查询并导出数据库。

```sh
printf '+10,2:domain/tcp->53\n\n' > services.cdbmake
mooncdb build --input services.cdbmake --output services.cdb
mooncdb get services.cdb --key-hex 646f6d61696e2f746370
mooncdb get services.cdb --key-hex 646f6d61696e2f746370 --all
mooncdb dump services.cdb --output services-export.cdbmake
```

`get` 以原始字节输出第一个匹配的值。使用 `--all` 时，命令按探测顺序为每个匹配项输出一条 cdbmake 记录，并以空行结束。十六进制键支持大小写，空字符串表示空键。

省略 `--input` 或将其设为 `-` 时，`build` 从标准输入读取。省略 `--output` 或将其设为 `-` 时，`dump` 写到标准输出。指定输出文件时，命令以独占方式创建文件，若目标已存在则退出并报错。

| 退出码 | 含义                              |
| ------ | --------------------------------- |
| 0      | 构建或导出完成，或查询命中        |
| 1      | 查询未命中，标准输出为空          |
| 2      | 参数、I/O、数据格式或资源限制错误 |

流式输出可能在后续操作报错前已写出部分记录。使用完整导出结果前，请检查退出码。

## 在 MoonBit 中使用

在 `moon.pkg` 中导入 `yzy726/mooncdb`。读取器支持内存中的不可变字节序列和可按偏移读取的数据源。

```moonbit
///|
test "readme lookup" {
  let records : Array[@mooncdb.Record] = [{ key: b"domain/tcp", value: b"53", }]
  let bytes = @mooncdb.build_bytes(records.iter())
  let reader = @mooncdb.Reader::from_bytes(bytes)
  assert_eq(reader.get(b"domain/tcp"[:]), Some(b"53"))
}
```

[API 指南](docs/API.md) · [CDB32 布局与限制](docs/FORMAT.md)

## 运行示例

使用 `moon build --release --target native` 构建两个原生可执行文件。将下方命令中的 `CLI` 和 `READ_COUNTER` 替换为 MoonBit 打印的对应可执行文件路径。Python 示例需要 Python 3.12 或更新版本。TinyCDB 在 Linux 上可用 GCC 或 Clang 编译，在 Windows 上可用 MinGW GCC 编译。

| 示例               | 运行方式                                                                                          |
| ------------------ | ------------------------------------------------------------------------------------------------- |
| 内存查询           | 在 `examples/memory_lookup` 中运行 `moon run --target js .` 或 `moon run --target native .` |
| 二进制往返         | `python examples/binary_roundtrip.py CLI`                                                       |
| 重复键与哈希碰撞   | `python examples/repeated_and_colliding_keys.py CLI`                                            |
| TinyCDB 双向互操作 | `python examples/tinycdb_both_ways.py CLI`                                                      |
| IANA 服务注册表    | `python examples/service_registry.py demo CLI READ_COUNTER`                                     |

IANA 示例使用仓库内的注册表快照。另一个示例会生成 100,000 条记录，可用 `python examples/offset_benchmark.py CLI READ_COUNTER` 运行。报告记录 `ReadAt` 接口的逻辑读取字节数、调用次数，以及固定命中和未命中样本的最大探测长度。

## 项目检查

```sh
moon fmt --check
moon check --target native --warn-list +73 --deny-warn --no-mbti
moon check --target js --deny-warn --no-mbti
moon test --target native
moon test --target js
moon info --target native
python tests/cli_test.py CLI
python tests/package_test.py
```

第三方数据来源与许可见 [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES)。MoonCDB 采用 [Apache-2.0 许可证](LICENSE)。
