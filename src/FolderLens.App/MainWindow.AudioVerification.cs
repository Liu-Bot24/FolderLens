using System.Text;
using Microsoft.UI.Xaml;
using Windows.Media.Playback;

namespace FolderLens.App;

public sealed partial class MainWindow
{
    private async Task VerifyAudioRecovery(string source,Dictionary<string,object> report)
    {
        string path=Path.Combine(source,"audio-recovery.wav");
        await File.WriteAllTextAsync(path,"invalid WAV");
        suppressFilters=true;SelectTag(Category,"all");suppressFilters=false;
        async Task SelectAudio()
        {
            await OpenRoot(source,true);if(scanTask is not null)await scanTask;
            if(queryBusy)await queryCompletion;
            await RefreshQuery();
            long ordinal=await catalog!.FindOrdinal(resultHandle!.Id,Path.GetFileName(path))??throw new InvalidOperationException("Missing audio recovery fixture.");
            await SelectBrowserOrdinal(results!,checked((int)ordinal),lifetime.Token);
        }
        await SelectAudio();AudioMute.IsChecked=true;
        int heartbeats=0;var heartbeat=DispatcherQueue.CreateTimer();heartbeat.Interval=TimeSpan.FromMilliseconds(20);heartbeat.Tick+=(_,_)=>heartbeats++;heartbeat.Start();
        try
        {
            await PlayAudioCore();
            await WaitUntil(()=>audio is null&&AudioState.Text.Contains("无法播放此音频"),TimeSpan.FromSeconds(8));
            if(audioTimer!.IsRunning||AudioPosition.IsEnabled||AudioPlayButton.Content as string!="播放")throw new InvalidOperationException("失败后试听控件未复位。");
            report["nativeMediaFailureRecovered"]=true;

            // Silent PCM keeps this fixture from making noise or changing system devices.
            using(var stream=File.Create(path))using(var writer=new BinaryWriter(stream,Encoding.ASCII))
            {
                const int dataLength=8000*2*5;
                writer.Write(Encoding.ASCII.GetBytes("RIFF"));writer.Write(36+dataLength);writer.Write(Encoding.ASCII.GetBytes("WAVEfmt "));
                writer.Write(16);writer.Write((short)1);writer.Write((short)1);writer.Write(8000);writer.Write(16000);writer.Write((short)2);writer.Write((short)16);
                writer.Write(Encoding.ASCII.GetBytes("data"));writer.Write(dataLength);writer.Write(new byte[dataLength]);
            }
            await SelectAudio();var binding=FilesGrid.ItemsSource;
            await PlayAudioCore();
            await WaitUntil(()=>audio?.PlaybackSession.PlaybackState==MediaPlaybackState.Playing,TimeSpan.FromSeconds(8));
            var playing=audio!;
            if(playing.AudioDevice is not null)throw new InvalidOperationException("试听意外固定到特定音频设备。");
            await WaitUntil(()=>playing.PlaybackSession.Position.TotalMilliseconds>100,TimeSpan.FromSeconds(5));
            long audioRequest=selection;
            bool live=false;
            QueueAudioEvent(playing,audioRequest,()=>live=true);
            await WaitUntil(()=>live,TimeSpan.FromSeconds(3));
            // Keep the ListView selection and its active preview in agreement.
            // A synthetic null selection lets a publication restore the old WAV.
            long next=await catalog!.FindOrdinal(resultHandle!.Id,Path.Combine("A","image-00.png"))??throw new InvalidOperationException("Missing next fixture.");
            if(!await SelectBrowserOrdinal(results!,checked((int)next),lifetime.Token)||selected?.Kind!="image"||audio is not null)
                throw new InvalidOperationException("选择图片没有停止旧音频。");
            var newFile=selected;long newRequest=selection;AudioState.Text="新文件";
            QueueAudioEvent(playing,audioRequest,()=>AudioState.Text="旧音频");
            var drained=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            DispatcherQueue.TryEnqueue(()=>drained.TrySetResult());
            await drained.Task.WaitAsync(TimeSpan.FromSeconds(3));await Task.Delay(250);
            if(audio is not null||AudioState.Text!="新文件"||audioTimer.IsRunning||newRequest!=selection||!ReferenceEquals(newFile,selected))
                throw new InvalidOperationException("旧音频回调改变了新文件状态。");
            if(!ReferenceEquals(binding,FilesGrid.ItemsSource)||heartbeats<5)throw new InvalidOperationException("试听失败或恢复打断了浏览界面。");
            report["retryPlaysWithSystemDefaultDevice"]=true;
            report["oldCallbacksDoNotChangeNewSelection"]=true;
            report["uiHeartbeats"]=heartbeats;
            report["physicalDeviceUnplugTested"]=false;
            report["status"]="PASS";
        }
        finally{heartbeat.Stop();StopAudio();}
    }
}
