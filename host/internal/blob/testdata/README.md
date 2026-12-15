# 测试 fixture

三张 HEIC 样本，全部由**合成画面**生成：`blobtest.Screen` 画出的白底灰条（没有任何文字、截图或真实内容），
用 macOS 的 `sips`（ImageIO，与应用写 HEIC 用的是同一个框架）以质量 50 编码。
Host 不编码 HEIC，所以解码的输入只能来自这样的样本。

| 文件 | 来源 | 用途 |
|---|---|---|
| `screen-v0.heic` | `blobtest.DefaultScreen(0)`，400×300 | 解码、遮挡、缩小；`internal/store` 的图像测试 |
| `screen-v1.heic` | `blobtest.DefaultScreen(1)`，400×300（右下角多一块色块） | 同上；畸形输入测试的底本 |
| `screen-odd.heic` | `blobtest.Screen(3, 2, 401, 301)` | 宽高都是奇数：检查解码器按文件里的裁剪信息裁回原尺寸 |

重新生成（只在 macOS 上）：

```sh
cd host && go test ./internal/blob -run TestFixtures -update-fixtures
```

等价于对每张合成画面的 PNG 执行 `sips -s format heic -s formatOptions 50 <png> --out <heic>`。
`TestFixtures_HEICSamplesAreTheSyntheticScreens` 每次运行都核对样本解码后与它的合成来源一致。
