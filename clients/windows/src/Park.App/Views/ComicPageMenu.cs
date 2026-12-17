using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Xaml.Controls;
using Park.App.Interop;
using Park.App.Shell;
using Park.Core.Localization;
using Park.Core.Models;
using Windows.Graphics.Imaging;
using Windows.Storage;
using Windows.Storage.Pickers;
using Windows.Storage.Streams;
using WinRT.Interop;

namespace Park.App.Views;

internal static class ComicPageMenu
{
    internal static MenuFlyout Create(ChapterPage page, MainWindow window, Func<ChapterPage, Task<IRandomAccessStream>> open,
        CancellationToken token, Action<string> feedback)
    {
        string title = L.Tr("第 {value0} 页", new Dictionary<string, object?> { ["value0"] = page.Index + 1 });
        var menu = new MenuFlyout();
        menu.Items.Add(new MenuFlyoutItem { Text = title, IsEnabled = false });
        foreach (bool share in new[] { false, true })
        {
            var item = new MenuFlyoutItem { Text = L.Tr(share ? "分享图片" : "另存为副本") };
            item.Click += async (_, _) =>
            {
                try
                {
                    using var original = await open(page);
                    var decoder = await BitmapDecoder.CreateAsync(original).AsTask(token);
                    var extension = decoder.DecoderInformation.FileExtensions.First();
                    original.Seek(0);
                    string name = $"page-{page.Index + 1:D4}{extension}";
                    if (share)
                    {
                        // 系统可在阅读页关闭后请求流。保留只读数据源，由接收方按需打开。
                        var source = new InMemoryRandomAccessStream();
                        await RandomAccessStream.CopyAsync(original, source).AsTask(token);
                        var file = await StorageFile.CreateStreamedFileAsync(name, async request =>
                        {
                            try
                            {
                                using var input = source.GetInputStreamAt(0);
                                await RandomAccessStream.CopyAsync(input, request);
                                await request.FlushAsync();
                                request.Dispose();
                            }
                            catch { request.FailAndClose(StreamedFileFailureMode.Failed); }
                        }, null).AsTask(token);
                        token.ThrowIfCancellationRequested();
                        window.ShareFile(file);
                    }
                    else
                    {
                        var picker = new FileSavePicker { SuggestedFileName = name, SuggestedStartLocation = PickerLocationId.PicturesLibrary };
                        InitializeWithWindow.Initialize(picker, NativeWindowHelper.GetHwnd(window));
                        picker.FileTypeChoices.Add(decoder.DecoderInformation.FriendlyName, [extension]);
                        var target = await picker.PickSaveFileAsync();
                        if (target is null || token.IsCancellationRequested) return;
                        using var transaction = await target.OpenTransactedWriteAsync();
                        transaction.Stream.Size = 0;
                        await RandomAccessStream.CopyAsync(original, transaction.Stream).AsTask(token);
                        await transaction.Stream.FlushAsync().AsTask(token);
                        await transaction.CommitAsync();
                    }
                }
                catch (Exception) when (token.IsCancellationRequested) { }
                catch (Exception) { feedback(L.Tr("操作失败，请重试")); }
            };
            menu.Items.Add(item);
        }
        return menu;
    }
}
