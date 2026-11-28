#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <AudioToolbox/AudioToolbox.h>
#import <stdatomic.h>

static void check(OSStatus status, NSString *action) {
    if (status) [NSException raise:@"Audio error" format:@"%@ (Core Audio %d)", action, (int)status];
}
static NSString *label(AudioObjectID device, AudioObjectPropertySelector key, UInt32 scope, UInt32 index) {
    AudioObjectPropertyAddress p = {key, scope, index};
    CFStringRef value = NULL;
    UInt32 size = sizeof(value);
    if (AudioObjectGetPropertyData(device, &p, 0, NULL, &size, &value)) return @"";
    return CFBridgingRelease(value) ?: @"";
}
static NSArray<NSNumber *> *objects(AudioObjectID obj, UInt32 key, UInt32 scope) {
    AudioObjectPropertyAddress p = {key, scope, 0};
    UInt32 size = 0;
    check(AudioObjectGetPropertyDataSize(obj, &p, 0, NULL, &size), @"Enumerating audio devices/streams");
    NSMutableData *data = [NSMutableData dataWithLength:size];
    check(AudioObjectGetPropertyData(obj, &p, 0, NULL, &size, data.mutableBytes), @"Reading audio devices/streams");
    NSMutableArray *ids = [NSMutableArray array];
    for (unsigned i=0; i<size/sizeof(AudioObjectID); i++) [ids addObject:@(((AudioObjectID *)data.bytes)[i])];
    return ids;
}
#define GLOBAL kAudioObjectPropertyScopeGlobal
#define INPUT kAudioObjectPropertyScopeInput
#define OUTPUT kAudioObjectPropertyScopeOutput
typedef struct {
    ExtAudioFileRef file[2];
    UInt32 channel[4];
    atomic_bool thru;
    UInt32 monitorPort[2];
    float scratch[2048 * 2];
    atomic_llong frames;
    atomic_int error;
    atomic_uint peaks[2];
    double nextSample;
    BOOL hasTimestamp;
} Capture;
static OSStatus recordBlock(AudioDeviceID device, const AudioTimeStamp *now, const AudioBufferList *in,
                            const AudioTimeStamp *when, AudioBufferList *out, const AudioTimeStamp *outTime, void *context) {
    Capture *c = context;
    if (out) for (unsigned b=0;b<out->mNumberBuffers;b++) {
        AudioBuffer buf=out->mBuffers[b];
        if (buf.mData) memset(buf.mData,0,buf.mDataByteSize);
    }
    if (atomic_load(&c->error)) return noErr;
    float *source[4] = {0};
    UInt32 stride[4] = {0}, frames = 0, base = 0;
    for (UInt32 b=0; b<in->mNumberBuffers; b++) {
        AudioBuffer buf = in->mBuffers[b];
        for (unsigned ch=0; ch<4; ch++) {
            UInt32 index = c->channel[ch];
            if (index<base || index>=base+buf.mNumberChannels) continue;
            UInt32 count = buf.mDataByteSize / (sizeof(float)*buf.mNumberChannels);
            if (!buf.mData || !count || (frames && count!=frames)) goto invalid;
            frames = count;
            source[ch] = (float *)buf.mData + index-base;
            stride[ch] = buf.mNumberChannels;
        }
        base += buf.mNumberChannels;
    }
    for (unsigned ch=0; ch<4; ch++) if (!source[ch]) goto invalid;
    if (out && atomic_load(&c->thru)) {
        UInt32 offset=0;
        for (unsigned b=0;b<out->mNumberBuffers;b++) {
            AudioBuffer buf=out->mBuffers[b];
            for (unsigned side=0;side<2;side++) {
                UInt32 port=c->monitorPort[side];
                if (!buf.mData || port<offset || port>=offset+buf.mNumberChannels) continue;
                UInt32 length=MIN(frames,buf.mDataByteSize/(sizeof(float)*buf.mNumberChannels));
                float *dst=(float *)buf.mData+port-offset;
                float gain=c->monitorPort[0]==c->monitorPort[1]?0.5f:1.0f;
                for (UInt32 f=0;f<length;f++) dst[f*buf.mNumberChannels]+=source[side][f*stride[side]]*gain;
            }
            offset+=buf.mNumberChannels;
        }
    }
    if (when->mFlags & kAudioTimeStampSampleTimeValid) {
        if (c->file[0] && c->hasTimestamp && fabs(when->mSampleTime-c->nextSample)>0.5) goto invalid;
        c->nextSample = when->mSampleTime+frames;
        c->hasTimestamp = YES;
    }
    for (UInt32 start=0; start<frames; start+=2048) {
        UInt32 n=MIN(2048,frames-start);
        for (unsigned track=0; track<2; track++) {
            float peak=0;
            for (UInt32 f=0; f<n; f++) for (unsigned side=0; side<2; side++) {
                unsigned ch=track*2+side;
                float sample=source[ch][(start+f)*stride[ch]];
                c->scratch[f*2+side]=sample;
                peak=fmaxf(peak,fabsf(sample));
            }
            unsigned value=(unsigned)(fminf(peak,4)*1000000);
            unsigned previous=atomic_load(&c->peaks[track]);
            while (previous<value && !atomic_compare_exchange_weak(&c->peaks[track],&previous,value)) {}
            if (!c->file[track]) continue;
            AudioBufferList list={1,{{2,n*2*sizeof(float),c->scratch}}};
            OSStatus err=ExtAudioFileWriteAsync(c->file[track],n,&list);
            if (err) { atomic_store(&c->error,err); return noErr; }
        }
        atomic_fetch_add(&c->frames,n);
    }
    return noErr;
invalid:
    atomic_store(&c->error,kAudioHardwareUnspecifiedError);
    return noErr;
}
static UInt32 streamChannels(AudioObjectID dev, double *rate) {
    UInt32 total=0;
    for (NSNumber *stream in objects(dev,kAudioDevicePropertyStreams,INPUT)) {
        AudioObjectPropertyAddress p={kAudioStreamPropertyVirtualFormat,GLOBAL,0};
        AudioStreamBasicDescription fmt={0};
        UInt32 size=sizeof(fmt);
        check(AudioObjectGetPropertyData(stream.unsignedIntValue,&p,0,NULL,&size,&fmt),@"Checking audio stream format");
        if (fmt.mFormatID!=kAudioFormatLinearPCM || !(fmt.mFormatFlags & kAudioFormatFlagIsFloat) ||
            fmt.mBitsPerChannel!=32 || (*rate && *rate!=fmt.mSampleRate))
            [NSException raise:@"Stream format" format:@"Audio streams must share a sample rate and use 32-bit float PCM."];
        *rate=fmt.mSampleRate;
        total+=fmt.mChannelsPerFrame;
    }
    return total;
}
static NSData *propertyData(AudioObjectID object, UInt32 key, UInt32 scope) {
    AudioObjectPropertyAddress p={key,scope,0};
    UInt32 size=0;
    if (AudioObjectGetPropertyDataSize(object,&p,0,NULL,&size) || !size) return nil;
    NSMutableData *data=[NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(object,&p,0,NULL,&size,data.mutableBytes)) return nil;
    return data;
}
static AudioStreamBasicDescription formatOf(AudioObjectID stream, UInt32 key) {
    NSData *data=propertyData(stream,key,GLOBAL);
    AudioStreamBasicDescription fmt={0};
    if (data.length==sizeof(fmt)) [data getBytes:&fmt length:sizeof(fmt)];
    return fmt;
}
static unsigned deviceChannels(AudioObjectID dev, UInt32 scope) {
    unsigned count=0;
    for (NSNumber *n in objects(dev,kAudioDevicePropertyStreams,scope))
        count+=formatOf(n.unsignedIntValue,kAudioStreamPropertyVirtualFormat).mChannelsPerFrame;
    return count;
}
@interface Recorder : NSObject <NSApplicationDelegate> {
    NSWindow *window;
    NSButton *transport,*play,*monitor,*chooseFolder;
    NSPopUpButton *encoding;
    NSTextField *destination;
    NSPopUpButton *devices[2],*ports[4];
    NSLevelIndicator *meters[2];
    NSTextField *values[2],*status,*formatLabel;
    NSTimer *timer;
    NSURL *folder;
    NSArray<AVAudioPlayer *> *players;
    AudioObjectID aggregate,tap;
    AudioDeviceIOProcID proc;
    Capture capture;
    double rate;
    unsigned formatPoll;
    AudioStreamBasicDescription activeFormat;
    BOOL running,writing,authorized,testing;
    long long lastFrames;
    NSDate *lastChange;
}
@end
@implementation Recorder
- (NSTextField *)text:(NSString *)string x:(int)x y:(int)y width:(int)width {
    NSTextField *v=[NSTextField wrappingLabelWithString:string];
    v.frame=NSMakeRect(x,y,width,24); [window.contentView addSubview:v]; return v;
}
- (NSPopUpButton *)menu:(int)x y:(int)y width:(int)width action:(SEL)action {
    NSPopUpButton *menu=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(x,y,width,28) pullsDown:NO];
    menu.target=self; menu.action=action; [window.contentView addSubview:menu]; return menu;
}
- (NSButton *)button:(NSString *)title x:(int)x width:(int)width action:(SEL)action {
    NSButton *button=[NSButton buttonWithTitle:title target:self action:action];
    button.frame=NSMakeRect(x,56,width,34); [window.contentView addSubview:button]; return button;
}
- (void)setupWindow {
    window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,610,403) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:NO];
    window.title=@"Jam Recorder";
    [self text:@"Source" x:20 y:368 width:235]; [self text:@"Left port" x:256 y:368 width:165]; [self text:@"Right port" x:429 y:368 width:165];
    for (int t=0;t<2;t++) {
        int y=334-t*81;
        devices[t]=[self menu:16 y:y width:235 action:@selector(deviceChanged:)];
        for(int side=0;side<2;side++) ports[2*t+side]=[self menu:252+173*side y:y width:173 action:@selector(portChanged:)];
        [self text:t?@"Computer audio":@"Input audio" x:21 y:y-32 width:115];
        meters[t]=[[NSLevelIndicator alloc] initWithFrame:NSMakeRect(139,y-28,354,14)];
        meters[t].levelIndicatorStyle=NSLevelIndicatorStyleContinuousCapacity;
        meters[t].minValue=-72; meters[t].maxValue=0; meters[t].warningValue=-9; meters[t].criticalValue=-1;
        meters[t].doubleValue=-72; [window.contentView addSubview:meters[t]];
        values[t]=[self text:@"−∞ dBFS" x:506 y:y-32 width:95];
    }
    monitor=[NSButton checkboxWithTitle:@"Monitor input through output" target:self action:@selector(monitorChanged:)];
    monitor.frame=NSMakeRect(19,191,260,24);
    monitor.state=[NSUserDefaults.standardUserDefaults boolForKey:@"monitorInput"];
    [window.contentView addSubview:monitor];
    [self text:@"WAV format" x:21 y:151 width:85];
    encoding=[self menu:105 y:149 width:180 action:@selector(encodingChanged:)];
    [encoding addItemsWithTitles:@[@"Match hardware",@"32-bit float"]];
    [encoding selectItemAtIndex:[NSUserDefaults.standardUserDefaults boolForKey:@"floatWAV"]?1:0];
    formatLabel=[self text:@"" x:297 y:151 width:300];
    chooseFolder=[self button:@"Save Folder…" x:16 width:125 action:@selector(chooseDestination:)];
    chooseFolder.frame=NSMakeRect(16,104,125,32);
    destination=[self text:@"" x:149 y:106 width:438];
    destination.lineBreakMode=NSLineBreakByTruncatingMiddle;
    [self displayDestination];
    transport=[self button:@"●  Record" x:16 width:145 action:@selector(toggle:)];
    transport.keyEquivalent=@" ";
    play=[self button:@"Play Last Take" x:168 width:155 action:@selector(playTake:)];
    [self button:@"Show Takes" x:446 width:146 action:@selector(show:)];
    status=[self text:@"Opening audio inputs…" x:21 y:11 width:570];
    status.frame=NSMakeRect(21,4,570,43);
    [window center]; [window setFrameAutosaveName:@"JamRecorderWindow"]; [window makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES];
}
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    [self setupWindow];
    NSURL *previous=[NSUserDefaults.standardUserDefaults URLForKey:@"lastTake"];
    if ([previous.URLByDeletingLastPathComponent.standardizedURL.path isEqual:self.root.standardizedURL.path] &&
        [NSFileManager.defaultManager fileExistsAtPath:previous.path]) folder=previous;
    testing=[NSProcessInfo.processInfo.arguments containsObject:@"--smoke"];
    @try { [self loadDevices]; } @catch(NSException *e) { status.stringValue=e.reason; }
    transport.enabled=NO;
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL allowed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->authorized=allowed;
            if (!allowed) { self->status.stringValue=@"Allow Microphone access in System Settings, then reopen Jam Recorder."; return; }
            [self configure];
            if (self->testing && self->running) [self toggle:nil];
        });
    }];
}
- (void)displayDestination {
    destination.stringValue=self.root.path.stringByAbbreviatingWithTildeInPath;
    destination.toolTip=self.root.path;
}
- (void)chooseDestination:(id)sender {
    NSOpenPanel *panel=NSOpenPanel.openPanel;
    panel.canChooseDirectories=YES; panel.canChooseFiles=NO; panel.canCreateDirectories=YES;
    panel.prompt=@"Save Recordings Here"; panel.directoryURL=self.root;
    [panel beginSheetModalForWindow:window completionHandler:^(NSModalResponse response) {
        if (response!=NSModalResponseOK) return;
        [self useDestination:panel.URL];
    }];
}
- (void)useDestination:(NSURL *)url {
    [NSUserDefaults.standardUserDefaults setURL:url forKey:@"recordingRoot"];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"lastTake"];
    folder=nil;
    [self displayDestination];
}
- (void)encodingChanged:(id)sender {
    [NSUserDefaults.standardUserDefaults setBool:encoding.indexOfSelectedItem==1 forKey:@"floatWAV"];
    if (running) formatLabel.stringValue=[NSString stringWithFormat:@"%.0f Hz · %@",rate,self.fileFormatText];
}
- (void)monitorChanged:(id)sender {
    BOOL enabled=monitor.state==NSControlStateValueOn;
    atomic_store(&capture.thru,enabled);
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:@"monitorInput"];
}
- (NSURL *)root {
    NSURL *saved=[NSUserDefaults.standardUserDefaults URLForKey:@"recordingRoot"];
    if (saved) return saved;
    return [[NSFileManager.defaultManager URLsForDirectory:NSMusicDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"Jam Recorder"];
}
- (void)show:(id)sender {
    NSURL *url=folder ?: self.root;
    if (![NSUserDefaults.standardUserDefaults URLForKey:@"recordingRoot"])
        [NSFileManager.defaultManager createDirectoryAtURL:url withIntermediateDirectories:YES attributes:nil error:nil];
    [NSWorkspace.sharedWorkspace openURL:url];
}
- (void)loadDevices {
    NSData *data=propertyData(kAudioObjectSystemObject,kAudioHardwarePropertyDefaultOutputDevice,GLOBAL);
    AudioObjectID defaultOut=0;
    if(data.length==sizeof(defaultOut)) [data getBytes:&defaultOut length:sizeof(defaultOut)];
    for (int t=0;t<2;t++) {
        NSString *saved=[NSUserDefaults.standardUserDefaults stringForKey:t?@"outputDevice":@"inputDevice"];
        NSInteger fallback=-1,selected=-1;
        for (NSNumber *n in objects(kAudioObjectSystemObject,kAudioHardwarePropertyDevices,GLOBAL)) {
            AudioObjectID dev=n.unsignedIntValue;
            if (!deviceChannels(dev,t?OUTPUT:INPUT)) continue;
            NSString *name=label(dev,kAudioObjectPropertyName,GLOBAL,0);
            [devices[t].menu addItemWithTitle:name action:nil keyEquivalent:@""];
            devices[t].lastItem.tag=dev;
            NSInteger idx=devices[t].numberOfItems-1;
            if (t?dev==defaultOut:([name containsString:@"Universal Audio Thunderbolt"] || [name localizedCaseInsensitiveContainsString:@"Apollo"])) fallback=idx;
            if ([saved isEqual:label(dev,kAudioDevicePropertyDeviceUID,GLOBAL,0)]) selected=idx;
        }
        [devices[t] selectItemAtIndex:saved.length?selected:fallback];
        [self loadPorts:t];
    }
}
- (void)loadPorts:(int)t {
    AudioObjectID dev=(UInt32)devices[t].selectedItem.tag;
    UInt32 scope=t?OUTPUT:INPUT, pair[2]={1,2};
    NSData *preferred=propertyData(dev,kAudioDevicePropertyPreferredChannelsForStereo,scope);
    if (t && preferred.length==sizeof(pair)) [preferred getBytes:pair length:sizeof(pair)];
    NSString *uid=label(dev,kAudioDevicePropertyDeviceUID,GLOBAL,0);
    UInt32 count=dev?deviceChannels(dev,scope):0;
    for (int side=0;side<2;side++) {
        NSPopUpButton *menu=ports[t*2+side];
        [menu removeAllItems];
        NSInteger chosen=MIN(MAX(pair[side],1u),count);
        for (int i=1;i<=count;i++) {
            NSString *name=label(dev,kAudioObjectPropertyElementName,scope,i);
            NSString *title=name.length?[NSString stringWithFormat:@"%d · %@",i,name]:[NSString stringWithFormat:@"Port %d",i];
            [menu addItemWithTitle:title]; menu.lastItem.tag=i;
            if (!t && ([name isEqual:[NSString stringWithFormat:@"LINE %d",7+side]] || [name isEqual:[NSString stringWithFormat:@"A LINE %d",7+side]])) chosen=i;
        }
        NSString *key=[NSString stringWithFormat:@"%@-%d-%d",uid,t,side];
        NSInteger saved=[NSUserDefaults.standardUserDefaults integerForKey:key];
        [menu selectItemWithTag:(saved>0 && saved<=count)?saved:chosen];
    }
}
- (void)deviceChanged:(NSPopUpButton *)sender {
    int t=sender==devices[1];
    [NSUserDefaults.standardUserDefaults setObject:label((UInt32)sender.selectedItem.tag,kAudioDevicePropertyDeviceUID,GLOBAL,0) forKey:t?@"outputDevice":@"inputDevice"];
    [self loadPorts:t]; [self configure];
}
- (void)portChanged:(NSPopUpButton *)sender {
    for(int i=0;i<4;i++) if (sender==ports[i]) {
        NSString *uid=label((UInt32)devices[i/2].selectedItem.tag,kAudioDevicePropertyDeviceUID,GLOBAL,0);
        [NSUserDefaults.standardUserDefaults setInteger:sender.selectedItem.tag forKey:[NSString stringWithFormat:@"%@-%d-%d",uid,i/2,i%2]];
    }
    [self configure];
}
- (void)configure {
    if (!authorized) return;
    [self finish];
    @try { [self start]; }
    @catch(NSException *e) { [self finish]; status.stringValue=e.reason; NSLog(@"%@",e.reason); }
}
- (void)start {
    memset(&capture,0,sizeof(capture)); rate=0;
    AudioObjectID dev=(UInt32)devices[0].selectedItem.tag, output=(UInt32)devices[1].selectedItem.tag;
    if (!dev || !output) [NSException raise:@"Device" format:@"Choose an input and a computer playback device."];
    UInt32 count=streamChannels(dev,&rate), base=0;
    for(int i=0;i<4;i++) if (!ports[i].selectedItem) [NSException raise:@"Port" format:@"Select left and right ports for both sources."];
    for(int i=0;i<2;i++) capture.channel[i]=(UInt32)ports[i].selectedItem.tag-1;
    NSInteger streamIndex=0;
    UInt32 left=(UInt32)ports[2].selectedItem.tag-1,right=(UInt32)ports[3].selectedItem.tag-1;
    BOOL found=NO;
    for (NSNumber *n in objects(output,kAudioDevicePropertyStreams,OUTPUT)) {
        UInt32 channels=formatOf(n.unsignedIntValue,kAudioStreamPropertyVirtualFormat).mChannelsPerFrame;
        if (left>=base && right>=base && left<base+channels && right<base+channels) { found=YES; break; }
        base+=channels; streamIndex++;
    }
    if (!found) [NSException raise:@"Ports" format:@"Choose computer ports on the same output stream."];
    NSString *outputUID=label(output,kAudioDevicePropertyDeviceUID,GLOBAL,0);
    pid_t pid=getpid();
    AudioObjectID ownProcess=0;
    AudioObjectPropertyAddress translate={kAudioHardwarePropertyTranslatePIDToProcessObject,GLOBAL,0};
    UInt32 size=sizeof(ownProcess);
    check(AudioObjectGetPropertyData(kAudioObjectSystemObject,&translate,sizeof(pid),&pid,&size,&ownProcess),@"Isolating the computer guide from input monitoring");
    CATapDescription *desc=[[CATapDescription alloc] initExcludingProcesses:@[@(ownProcess)] andDeviceUID:outputUID withStream:streamIndex];
    desc.name=@"Jam Recorder System Guide"; desc.privateTap=YES;
    check(AudioHardwareCreateProcessTap(desc,&tap),@"Opening system audio capture");
    NSString *uid=label(dev,kAudioDevicePropertyDeviceUID,GLOBAL,0);
    NSMutableArray *members=[NSMutableArray arrayWithObject:@{@kAudioSubDeviceUIDKey:uid}];
    UInt32 outputOffset=0;
    if (dev!=output) {
        outputOffset=deviceChannels(dev,OUTPUT);
        [members addObject:@{@kAudioSubDeviceUIDKey:outputUID,@kAudioSubDeviceDriftCompensationKey:@YES}];
        count+=deviceChannels(output,INPUT);
    }
    capture.monitorPort[0]=outputOffset+left; capture.monitorPort[1]=outputOffset+right;
    atomic_store(&capture.thru,monitor.state==NSControlStateValueOn);
    NSDictionary *config=@{
        @kAudioAggregateDeviceNameKey:@"Jam Recorder Capture",
        @kAudioAggregateDeviceUIDKey:NSUUID.UUID.UUIDString,
        @kAudioAggregateDeviceIsPrivateKey:@YES,
        @kAudioAggregateDeviceMainSubDeviceKey:uid,
        @kAudioAggregateDeviceSubDeviceListKey:members,
        @kAudioAggregateDeviceTapListKey:@[@{@kAudioSubTapUIDKey:desc.UUID.UUIDString,@kAudioSubTapDriftCompensationKey:@YES}],
        @kAudioAggregateDeviceTapAutoStartKey:@YES
    };
    check(AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)config,&aggregate),@"Joining Apollo and system audio clocks");
    UInt32 combined=streamChannels(aggregate,&rate);
    capture.channel[2]=count+left-base; capture.channel[3]=count+right-base;
    if (combined<=MAX(capture.channel[2],capture.channel[3]))
        [NSException raise:@"Routing" format:@"The system tap does not expose the selected output ports."];
    check(AudioDeviceCreateIOProcID(aggregate,recordBlock,&capture,&proc),@"Preparing audio meters");
    check(AudioDeviceStart(aggregate,proc),@"Starting audio meters");
    activeFormat=self.sourceFormat;
    running=YES; transport.title=@"●  Record"; transport.enabled=YES; lastFrames=0; lastChange=NSDate.date;
    status.stringValue=@"Ready";
    formatLabel.stringValue=[NSString stringWithFormat:@"%.0f Hz · %@",rate,[self fileFormatText]];
    timer=[NSTimer scheduledTimerWithTimeInterval:0.08 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
}
- (AudioStreamBasicDescription)sourceFormat {
    UInt32 base=0;
    for (NSNumber *n in objects((UInt32)devices[0].selectedItem.tag,kAudioDevicePropertyStreams,INPUT)) {
        AudioStreamBasicDescription fmt=formatOf(n.unsignedIntValue,kAudioStreamPropertyPhysicalFormat);
        UInt32 width=formatOf(n.unsignedIntValue,kAudioStreamPropertyVirtualFormat).mChannelsPerFrame;
        if (capture.channel[0]>=base && capture.channel[0]<base+width) return fmt;
        base+=width;
    }
    return (AudioStreamBasicDescription){0};
}
- (NSString *)fileFormatText {
    if (encoding.indexOfSelectedItem==1) return @"32-bit float WAV · hardware clock";
    AudioStreamBasicDescription fmt=self.sourceFormat;
    return [NSString stringWithFormat:@"%u-bit %@ WAV · hardware clock",fmt.mBitsPerChannel,(fmt.mFormatFlags&kAudioFormatFlagIsFloat)?@"float":@"PCM"];
}
- (void)setRoutingEnabled:(BOOL)enabled {
    chooseFolder.enabled=enabled; encoding.enabled=enabled;
    for (int i=0;i<2;i++) devices[i].enabled=enabled;
    for (int i=0;i<4;i++) ports[i].enabled=enabled;
}
- (void)toggle:(id)sender {
    if (!running) { [self configure]; return; }
    if (writing) {
        [self finish]; NSString *message=status.stringValue;
        [self configure]; if(running) status.stringValue=message;
        return;
    }
    [self stopPlayback];
    @try {
        check(AudioDeviceStop(aggregate,proc),@"Arming recording");
        capture.hasTimestamp=NO;
        atomic_store(&capture.frames,0);
        lastFrames=0; lastChange=NSDate.date;
        [self openFiles];
        writing=YES;
        check(AudioDeviceStart(aggregate,proc),@"Starting take");
        transport.title=@"■  Stop"; play.enabled=NO;
        [self setRoutingEnabled:NO];
    } @catch(NSException *e) { [self configure]; status.stringValue=e.reason; }
}
- (void)openFiles {
    NSURL *root=self.root;
    BOOL isDir=NO;
    if ([NSUserDefaults.standardUserDefaults URLForKey:@"recordingRoot"] &&
        ![NSFileManager.defaultManager fileExistsAtPath:root.path isDirectory:&isDir])
        [NSException raise:@"Destination unavailable" format:@"Reconnect the save folder or choose another one."];
    NSDateFormatter *date=[NSDateFormatter new]; date.dateFormat=@"yyyy-MM-dd HH.mm.ss";
    folder=[self.root URLByAppendingPathComponent:[NSString stringWithFormat:@"%@ %@",[date stringFromDate:NSDate.date],[NSUUID.UUID.UUIDString substringToIndex:6]]];
    NSError *error=nil;
    if (![NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:&error])
        [NSException raise:@"Take folder" format:@"%@",error.localizedDescription];
    AudioStreamBasicDescription fmt={rate,kAudioFormatLinearPCM,kAudioFormatFlagsNativeFloatPacked,8,1,8,2,32,0};
    AudioStreamBasicDescription disk=self.sourceFormat;
    if (encoding.indexOfSelectedItem==1) disk=fmt;
    UInt32 bits=disk.mBitsPerChannel;
    if (disk.mFormatID!=kAudioFormatLinearPCM || !(bits==16 || bits==24 || bits==32 || bits==64))
        [NSException raise:@"Format" format:@"Unsupported input physical format (%u bits).",bits];
    UInt32 flags=(disk.mFormatFlags & kAudioFormatFlagIsFloat)?kAudioFormatFlagIsFloat:kAudioFormatFlagIsSignedInteger;
    UInt32 bytes=2*(bits/8);
    disk=(AudioStreamBasicDescription){rate,kAudioFormatLinearPCM,flags|kAudioFormatFlagIsPacked,bytes,1,bytes,2,bits,0};
    NSArray *names=@[@"Input.wav",@"System Guide.wav"];
    for (int i=0;i<2;i++) {
        NSURL *url=[folder URLByAppendingPathComponent:names[i]];
        check(ExtAudioFileCreateWithURL((__bridge CFURLRef)url,kAudioFileWAVEType,&disk,NULL,0,&capture.file[i]),@"Creating stereo WAV");
        AudioFileID audioFile=NULL;
        UInt32 size=sizeof(audioFile),defer=0;
        check(ExtAudioFileGetProperty(capture.file[i],kExtAudioFileProperty_AudioFile,&size,&audioFile),@"Opening WAV header");
        check(AudioFileSetProperty(audioFile,kAudioFilePropertyDeferSizeUpdates,sizeof(defer),&defer),@"Enabling readable WAV headers during capture");
        check(ExtAudioFileSetProperty(capture.file[i],kExtAudioFileProperty_ClientDataFormat,sizeof(fmt),&fmt),@"Matching device bit depth");
        check(ExtAudioFileWriteAsync(capture.file[i],0,NULL),@"Preparing recording buffer");
    }
}
- (void)stopPlayback {
    for (AVAudioPlayer *p in players) [p stop];
    players=nil; play.title=@"Play Last Take";
}
- (void)playTake:(id)sender {
    if (players.firstObject.isPlaying) { [self stopPlayback]; return; }
    [self stopPlayback];
    NSArray *dirs=[[NSFileManager.defaultManager contentsOfDirectoryAtURL:self.root includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:nil] sortedArrayUsingComparator:^NSComparisonResult(NSURL *a,NSURL *b){ return [b.lastPathComponent compare:a.lastPathComponent]; }];
    for (NSURL *dir in dirs) {
        NSMutableArray *pair=[NSMutableArray array];
        for (NSURL *url in [NSFileManager.defaultManager contentsOfDirectoryAtURL:dir includingPropertiesForKeys:nil options:0 error:nil]) {
            if (![@[@"Input.wav",@"Synth - LINE 7-8.wav",@"System Guide.wav"] containsObject:url.lastPathComponent]) continue;
            AVAudioPlayer *p=[[AVAudioPlayer alloc] initWithContentsOfURL:url error:nil];
            if(p.duration>0 && [p prepareToPlay]) [pair addObject:p];
        }
        if(pair.count!=2) continue;
        players=pair; NSTimeInterval start=players.firstObject.deviceCurrentTime+0.15;
        for (AVAudioPlayer *p in players) if (![p playAtTime:start]) { [self stopPlayback]; status.stringValue=@"Could not start playback."; return; }
        play.title=@"Stop Playback"; status.stringValue=[@"Playing " stringByAppendingString:dir.lastPathComponent]; return;
    }
    status.stringValue=@"No completed take to play.";
}
- (void)tick:(id)sender {
    long long frames=atomic_load(&capture.frames);
    if (frames!=lastFrames) { lastFrames=frames; lastChange=NSDate.date; }
    if (atomic_load(&capture.error) || -lastChange.timeIntervalSinceNow>5) {
        [self finish]; status.stringValue=@"Capture interrupted. Check device connection and format. Press Retry to reconnect."; return;
    }
    for (int i=0;i<2;i++) {
        unsigned peak=atomic_exchange(&capture.peaks[i],0);
        double db=peak?20*log10(peak/1000000.0):-120;
        meters[i].doubleValue=fmax(-72,fmax(db,meters[i].doubleValue-5));
        values[i].stringValue=db < -72?@"−∞ dBFS":[NSString stringWithFormat:@"%.1f dBFS",db];
    }
    if (players && !players.firstObject.isPlaying && players.firstObject.currentTime==0) { [self stopPlayback]; status.stringValue=@"Ready"; }
    if (++formatPoll % 8 == 0) {
        AudioStreamBasicDescription current=self.sourceFormat;
        if(current.mSampleRate!=activeFormat.mSampleRate || current.mBitsPerChannel!=activeFormat.mBitsPerChannel || current.mFormatFlags!=activeFormat.mFormatFlags) {
            BOOL wasWriting=writing;
            [self configure];
            if(wasWriting && running) status.stringValue=@"Device format changed. Take ended. Ready at the new format.";
            return;
        }
    }
    if (!writing) return;
    int sec=(int)(frames/rate);
    status.stringValue=[NSString stringWithFormat:@"Recording   %02d:%02d",sec/60,sec%60];
    if (testing && sec>=5) { [self toggle:nil]; [NSApp terminate:nil]; }
}
- (void)finish {
    [timer invalidate]; timer=nil;
    if (running) AudioDeviceStop(aggregate,proc);
    if (proc) { AudioDeviceDestroyIOProcID(aggregate,proc); proc=NULL; }
    BOOL failed=atomic_load(&capture.error)!=0;
    for (int i=0;i<2;i++) if (capture.file[i]) {
        if (ExtAudioFileDispose(capture.file[i])) failed=YES;
        capture.file[i]=NULL;
    }
    if (aggregate) { AudioHardwareDestroyAggregateDevice(aggregate); aggregate=0; }
    if (tap) { AudioHardwareDestroyProcessTap(tap); tap=0; }
    running=NO; transport.title=@"Retry"; transport.enabled=authorized;
    play.enabled=YES; [self setRoutingEnabled:YES];
    if (writing) status.stringValue=failed?@"Recording error. Take may be incomplete.":[NSString stringWithFormat:@"Saved %@",folder.lastPathComponent];
    if (writing && !failed) [NSUserDefaults.standardUserDefaults setURL:folder forKey:@"lastTake"];
    writing=NO;
    for(int i=0;i<2;i++) { meters[i].doubleValue=-72; values[i].stringValue=@"−∞ dBFS"; }

}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { return YES; }
- (void)applicationWillTerminate:(NSNotification *)note { if (running) [self finish]; }
@end
int main(void) {
    @autoreleasepool {
        NSApplication *app=NSApplication.sharedApplication;
        Recorder *delegate=[Recorder new];
        app.delegate=delegate; [app setActivationPolicy:NSApplicationActivationPolicyRegular]; [app run];
        (void)CFBridgingRetain(delegate);
    }
    return 0;
}
