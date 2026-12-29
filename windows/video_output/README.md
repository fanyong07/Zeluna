# Windows 视频纹理回归

Flutter 仍使用锁定的 media_kit_video 2.0.1 注册插件并链接原来的库。overlay.cmake 只在构建目录中组装 C++ 源码。升级依赖时要检查上游实现，重新跑原版对照和本地测试，优先移除已被上游解决的覆盖。

所有创建、尺寸变更、绘制和销毁在同一队列执行。每个 Flutter 纹理只持有自己的描述符。退役先阻止新读取，再保留旧的共享纹理直到注销完成。解除 mpv 回调、释放渲染上下文和绘图表面后才确认销毁，不等待 Flutter 的异步注销。软件绘制的行跨度必须使用 size_t。

## 尺寸事件与软件转向

锁定的 Dart 插件订阅 `video-params`，会将转向后的宽高交给 `SetSize`。渲染队列不再同步查询播放核心。先到的更新会在尺寸可用时补绘，重复尺寸不会额外绘制。`render_queue` 检查双实例回收，`signal_first` 和 `size_first` 检查暂停时两种事件顺序。

Windows 软件回退单独订阅片源的宽、高与转向。保护过滤器就绪前不向像素缓冲绘图。普通方向直接写出，180° 原位翻转，90° 和 270° 借用一张临时帧转置。`software_rotation` 检查四个方向的实际像素位置、同尺寸反向切换、迟到回执，以及 Flutter 归还旧画面时能否补绘暂停帧。纹理退役后归还不应触发新绘制。`software_filter_error` 检查过滤器失败时只报告一次。详见 `LOCAL_PATCH.md` 的锁定版本与升级核查条件。

## EGL 绑定与释放

创建和释放 GL 渲染器时，在本线程确认当前绑定为该输出的 GL 上下文。首次绑定失败允许立即重试一次，启动时仍无法绑定则使用软件绘制。销毁时如果只有绘图表面失效，可尝试无表面绑定原上下文。若仍无法绑定，先断开回调、注销纹理，再通过 `video_output_release_failed` 明确拒绝确认销毁。管理器暂留此渲染器，Dart 需保留并隔离对应的 mpv 核心。若设备始终无法恢复，资源可能保留到进程退出。仅在本输出仍绑定且两次解绑失败时，尝试释放当前线程上的 EGL 状态。

退役表面最多尝试三轮释放。持续失败时管理器保留尚未释放的所有权并拒绝成功回执，后续重试不会二次释放已销毁的 mpv 渲染上下文。`egl_start`、`egl_dispose` 和 `egl_release` 验证启动回退与释放失败后的隔离、再次释放。`angle_lifetime` 验证绑定、解绑、无表面释放和另一实例仍在播放时的连续退出。`live_post` 在测试副本中强制任务队列拒绝一次通知，确认异常不会越过 mpv 的 C 回调，后续帧仍可入队。

## Windows GPU 计时

仅在当前 Windows ANGLE 向 libmpv 提供函数的回调里，对可选的 `glQueryCounterEXT` 返回空指针。这会让锁定版 libmpv 停用逐帧 GPU 计时。硬件解码、像素渲染和其他 GL 接口保持原样。libmpv 初始化渲染上下文时会提示一次找不到该可选函数，保留这条提示和其他日志。独立测试 `gl_timer` 检查过滤范围。

升级 ANGLE 或 libmpv 时，在同一台机器用同一段本地视频做开启和关闭计时的对照，分别验证硬解与软解。预热后至少观察两分钟，比较每帧进程私有字节增量、实际绘制次数、CPU、帧率和显示纹理像素。确认开启计时也不再持续增长后，移除此兼容处理。

## 独立复测

在客户端根目录，用已有的 Flutter 插件链接、CMake 和 Visual Studio 2022 x64 运行以下命令。夹具不启动 Flutter，也不下载媒体。

~~~powershell
cmake -S windows/video_output/test -B build/video_fixture/baseline -G "Visual Studio 17 2022" -A x64 -DUPSTREAM=ON
cmake --build build/video_fixture/baseline --config Release
ctest --test-dir build/video_fixture/baseline -C Release -V

cmake -S windows/video_output/test -B build/video_fixture/patched -G "Visual Studio 17 2022" -A x64 -DUPSTREAM=OFF
cmake --build build/video_fixture/patched --config Release
ctest --test-dir build/video_fixture/patched -C Release -V
~~~

原版是负对照，预期四项均失败。旧 ID 在换代后会读到新宽度，软件行跨度只给了 4 字节，空 ID 和延迟注销会阻塞释放。补丁版还测试高频解码通知下 200 次尺寸交替，保留所有旧纹理直至析构后才完成回调，以及首次 GPU 上下文创建失败时的软件输出。

## 播放中改变尺寸

释放正在使用的 mpv 渲染上下文会停掉当前视频轨，直到下一次打开媒体。播放中保留 GL 上下文，只更换纹理。GPU 限长边 4096、短边 2160，软件输出限长边 1920、短边 1080，分配前等比缩小。首次失败先确认回滚完整，再重试原尺寸一次。仍失败优先复用比例相同且有效的旧纹理，否则尝试一次半尺寸。后续帧复用已经成功的尺寸，直到输入尺寸改变。若连半尺寸也失败、纹理注册失败或帧无法提交，向 Dart 报告一次零 ID，不把 1×1 占位纹理当作画面。

`live_*` 用锁定版 libmpv 的接口约定模拟释放活跃上下文的后果，覆盖单次和持续故障、首集、不同宽高比、分配和注册失败、回滚损坏及提交失败。实机还需用带画面编号的连续剧集注入纹理分配失败，核对每一集的可见编号。只有音轨、进度或渲染调用记录不能证明画面正常。

另一组测试编译实际 ANGLE 生命周期代码，模拟 D3D 分配与 EGL 表面创建失败。200 次尺寸切换与 200 次回滚期间，校验旧画面仍可绑定，成功切换后只持有一张 EGL 表面和一个上下文，退出后计数归零。另用真实 Windows SDK 编译 D3D 与 COM 设备层，不创建显卡设备。

夹具编译实际输出控制器、管理器和线程池，用受控对象替代 Flutter 注册器、ANGLE 和 libmpv。它验证回调、资源所有权和接口参数，不能确诊特定机器的进程退出。实际应用还需在 Windows 观察自然连播、切换分辨率、退回播放页和关闭窗口的表现。


## 固定尺寸通知成本

两次构建还可分别用同一可执行文件的 fixed_frames 模式检查回调排队成本，以下命令在客户端根目录运行。

~~~powershell
& .\build\video_fixture\baseline\Release\output_fixture.exe fixed_frames
& .\build\video_fixture\patched\Release\output_fixture.exe fixed_frames
~~~

每次等到模拟 Flutter 完成上一张纹理的读取再发下一条 mpv 通知。预热 1,000 次后每 5,000 次采集进程私有字节数和句柄数，共 25,000 次。它只用于隔离队列和回调开销，排除了真实渲染设备、解码器和多帧积压的影响。
