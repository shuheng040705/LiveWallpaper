# 场景特效按需转译

加载场景时，SceneDocument 先检查对象引用的特效，再决定哪些图层可以保留。预转译清单可满足请求时沿用现有 Metal 管线。清单中缺少特效或组合，且场景带有对应的 effect.json 时，应用会整理一批转译请求。已知内置特效的同名工坊副本保留原有的 basename 回退。

每个场景独立保存补译结果。解析器继续按原名处理脚本和可见性，渲染器按场景内的变体键选择管线。同名特效的组合、各 pass 的贴图槽占用都参与区分。共享头文件、材质和编译器随应用安装，运行时无需联网。工具只在加载时执行，渲染循环沿用 WEEffectChain。

## 缓存和失败处理

- 缓存位于 ~/Library/Caches/com.a55555.livewallpaper/ShaderCompiler，按整批输入的 SHA-256 命名。输入包含工具版本、包内着色器和材质、请求的特效定义、纹理头信息和组合。更新包后，下次加载场景会按新内容查找缓存。完全命中内置清单的特效仍由清单维护。
- 磁盘缓存保留最多约 128 MiB，含转译错误的结果一小时后重试。新内容会立即使用新键。缓存中保存 Metal 源码与反射数据，加载时仍需由本机 Metal 验证管线。
- 转译进程在独立的临时目录和沙盒中运行。每批最多 48 个变体、8 MiB 包内文本，每个特效最多 32 个 pass。工具超时、输入超限或 Metal 编译失败时保留原有渲染路径。诊断日志位于 ~/Library/Logs/LiveWallpaper/livewallpaper.log，搜索 RuntimeFX。
- 运行时变体支持顶点与片元着色器的二维贴图采样。图层和全屏后处理分别按每个 pass 绑定材质贴图、场景覆盖、采样设置和分辨率。缺少源码的外部依赖、仅靠脚本生成的特效、立方体贴图和存储缓冲仍不在覆盖范围内。文件变化由下一次场景加载处理。

## 本地验证

首次构建会下载固定版本的构建依赖，包括 glslang、SPIRV-Cross 和 Python 运行时。工具保存在 .build/shader-tools，无需改动预转译清单。用以下命令可在不部署的情况下测试。

~~~sh
NO_DEPLOY=1 ./build.sh
WE_TEST_APP=LiveWallpaper.app python3 -m unittest discover tools/tests
python3 tools/we_runtime_check.py --app LiveWallpaper.app --out .build/scene-check
~~~

检查器会逐个启动应用，通过合成音频、固定步长和 105 帧预热生成 PNG 及 report.json。可用 --library 指定其他库，用 --baseline 指定过去的 report.json。命令行的临时库路径只在测试进程中生效。WP_NO_RUNTIME_FX=1 可禁用运行时转译进行对照。

报告分开记录运行时通过验证和实际执行绘制的变体、转译错误以及引擎报告的缺口。被可见性条件关闭的特效可能只编译而没有绘制。执行失败、转译报错、相对基线新增缺口或运行时绘制变体减少都会导致检查器返回非零状态。特效移入内置清单后也可能减少运行时绘制数，需要核对变化。画面与原引擎的视觉一致性仍须单独比对。
