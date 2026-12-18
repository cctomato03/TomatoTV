import { common } from '@kit.AbilityKit';
import { KeyCode } from '@kit.InputKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { image } from '@kit.ImageKit';
import { AppContainer } from '../../app/AppContainer';
import { FileEntry } from '../../model/FileEntry';
import { PreviewKind } from '../../model/FileKinds';
import { FileSource } from '../../model/FileSource';
import { MediaParam, NavDefaults } from '../../navigation/AppNav';
import { AudioEngine, AudioMetadata } from '../../media/AudioEngine';
import { AudioPlayMode, MediaDefaults, AudioState, PlaybackSpeeds, PlaylistItem } from '../../media/MediaTypes';
import { LyricLine, LyricsRepository } from '../../media/LyricsRepository';
import { PlayableMedia } from '../../data/fs/FileSystemClient';
import { AudioTagOverride, AudioTagStore } from '../../data/store/AudioTagStore';
import { ImageLoader, LoadedImage } from '../../utils/ImageLoader';
import { Fmt } from '../../utils/Format';
import { Symbols } from '../../components/Symbols';
import { Logger } from '../../utils/Logger';
import { WindowTheme } from '../../utils/WindowTheme';

/** 元数据编辑输入行参数（@Builder 单参数对象，保证状态变更可刷新） */
interface AudioEditField {
  label: string;
  value: string;
  onChange: (value: string) => void;
}

/** 音频播放页（规范 §7.11）：当前目录播放列表、封面、歌词、后台播放 */
@Component
export struct AudioPlayerPage {
  stack: NavPathStack = new NavPathStack();
  param: MediaParam = NavDefaults.media();

  @State audioState: AudioState = MediaDefaults.audioState();
  @State showInfo: boolean = false;
  @State sheetMode: string = 'none';
  @State speedLabel: string = '1x';
  @State playMode: string = AudioPlayMode.LIST;
  @State infoFormat: string = '';
  @State infoSize: number = 0;
  /** 元数据编辑态 */
  @State editing: boolean = false;
  @State editTitle: string = '';
  @State editArtist: string = '';
  @State editAlbum: string = '';
  @State editAlbumArtist: string = '';
  @State editComposer: string = '';
  @State editGenre: string = '';
  @State editDate: string = '';
  @State editComment: string = '';
  @State editCover: image.PixelMap | null = null;
  /** 滚动歌词 */
  @State lyricLines: LyricLine[] = [];
  @State lyricIndex: number = -1;
  @State lyricsSynced: boolean = false;

  private engine: AudioEngine = new AudioEngine();
  private container: AppContainer = AppContainer.get();
  private loadToken: number = 0;
  private usedStream: boolean = false;
  private retriedCache: boolean = false;
  private playlistEntries: FileEntry[] = [];
  private tagStore: AudioTagStore = new AudioTagStore();
  private originalMetadata: AudioMetadata | null = null;
  private editCoverPath: string = '';
  private lastLyricsRaw: string | null = null;
  private lyricScroller: Scroller = new Scroller();
  private playlistScroller: Scroller = new Scroller();
  /** 随机播放队列：洗牌后依次消费，避免“随机”总是落到下一首 */
  private shuffleQueue: number[] = [];

  aboutToAppear(): void {
    WindowTheme.light();
    this.engine.onChange((state: AudioState) => {
      this.audioState = state;
      this.speedLabel = PlaybackSpeeds.label(state.speed);
      this.syncLyricsFromState(state);
      // 只有播放器本身失败才回退到整文件缓存；歌词缺失/查询失败不触发回退
      if (state.playbackError !== null && this.usedStream && !this.retriedCache) {
        this.retriedCache = true;
        Logger.warn('AudioPlayerPage', '流式播放失败，回退为本地缓存播放');
        this.playIndex(this.audioState.playlistIndex);
      }
    });
    this.engine.bindSessionCommands(() => {
      this.playNextByMode();
    }, () => {
      this.playIndex(this.audioState.playlistIndex - 1);
    });
    this.engine.bindCompletion(() => {
      this.handleTrackCompleted();
    });
    const context: common.UIAbilityContext | null = this.container.context();
    if (context !== null) {
      this.tagStore.init(context);
      this.engine.ensureSession(context);
    }
    this.bootstrap();
  }

  aboutToDisappear(): void {
    WindowTheme.light();
    this.engine.release();
  }

  /** 歌词变化时重新解析；播放位置变化时滚动到当前行 */
  private syncLyricsFromState(state: AudioState): void {
    if (state.lyrics !== this.lastLyricsRaw) {
      this.lastLyricsRaw = state.lyrics;
      this.lyricLines = LyricsRepository.parseSynced(state.lyrics);
      this.lyricsSynced = LyricsRepository.isSynced(this.lyricLines);
      this.lyricIndex = -1;
      this.scrollLyrics(true);
      return;
    }
    this.scrollLyrics(false);
  }

  private scrollLyrics(force: boolean): void {
    if (!this.lyricsSynced || this.lyricLines.length === 0) {
      return;
    }
    const index: number = LyricsRepository.indexAt(this.lyricLines, this.audioState.positionMs);
    if (!force && index === this.lyricIndex) {
      return;
    }
    this.lyricIndex = index;
    if (index < 0) {
      return;
    }
    const smooth: boolean = !force;
    setTimeout(() => {
      try {
        this.lyricScroller.scrollToIndex(index, smooth, ScrollAlign.CENTER);
      } catch (err) {
        // 列表尚未渲染完成时忽略，下一次位置更新会再次滚动
      }
    }, 80);
  }

  private static fallbackMetadata(name: string): AudioMetadata {
    return {
      title: name,
      artist: '',
      album: '',
      albumArtist: '',
      composer: '',
      genre: '',
      date: '',
      comment: '',
      albumArt: null
    };
  }

  private currentItemPath(): string {
    const playlist: PlaylistItem[] = this.audioState.playlist;
    const index: number = this.audioState.playlistIndex;
    if (index >= 0 && index < playlist.length) {
      return playlist[index].path;
    }
    return this.param.path;
  }

  private async bootstrap(): Promise<void> {
    const source: FileSource | null = this.container.findSource(this.param.sourceId);
    if (source === null) {
      return;
    }
    try {
      const parent: string = AudioPlayerPage.parentOf(this.param.path);
      const entries: FileEntry[] = await this.container.repository!.list(source, parent);
      const playlist: PlaylistItem[] = [];
      let index: number = 0;
      this.playlistEntries = [];
      for (const entry of entries) {
        if (!entry.isDirectory && entry.kind === PreviewKind.AUDIO) {
          if (entry.path === this.param.path) {
            index = playlist.length;
          }
          playlist.push({ path: entry.path, name: entry.name, size: entry.size });
          this.playlistEntries.push(entry);
        }
      }
      if (playlist.length === 0) {
        playlist.push({ path: this.param.path, name: this.param.name, size: this.param.size });
      }
      this.engine.setPlaylistState(playlist, index);
      await this.playIndex(index);
    } catch (err) {
      Logger.error('AudioPlayerPage', '构建播放列表失败', err as Error);
      this.engine.setPlaylistState([{ path: this.param.path, name: this.param.name, size: this.param.size }], 0);
      await this.playIndex(0);
    }
  }

  private static extensionOf(name: string): string {
    const dot: number = name.lastIndexOf('.');
    return dot > 0 && dot < name.length - 1 ? name.substring(dot + 1).toUpperCase() : '';
  }

  private static parentOf(path: string): string {
    const trimmed: string = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    const slash: number = trimmed.lastIndexOf('/');
    return slash > 0 ? trimmed.substring(0, slash) : '/';
  }

  private async playIndex(index: number): Promise<void> {
    const playlist: PlaylistItem[] = this.audioState.playlist;
    if (playlist.length === 0) {
      return;
    }
    let target: number = index;
    if (target < 0) {
      target = playlist.length - 1;
    }
    if (target >= playlist.length) {
      target = 0;
    }
    const source: FileSource | null = this.container.findSource(this.param.sourceId);
    if (source === null) {
      return;
    }
    const token: number = this.loadToken + 1;
    this.loadToken = token;
    this.engine.resetForTrack(target);
    const item: PlaylistItem = playlist[target];
    this.infoSize = item.size;
    this.infoFormat = AudioPlayerPage.extensionOf(item.name);
    const allowStream: boolean = !this.retriedCache;
    // 只有"这一次重试"走缓存；后续切歌重新尝试流式播放
    this.retriedCache = false;
    try {
      const playable: PlayableMedia = await this.container.repository!.playable(source, {
        name: item.name,
        path: item.path,
        isDirectory: false,
        size: item.size,
        lastModified: 0,
        mimeType: '',
        kind: PreviewKind.AUDIO
      }, allowStream);
      this.usedStream = playable.url.length > 0;
      Logger.info('AudioPlayerPage', `播放来源: ${this.usedStream ? 'stream ' + playable.url : 'fd ' + playable.fd}`);
      if (token !== this.loadToken) {
        return;
      }
      await this.engine.open(playable);
      if (token !== this.loadToken) {
        return;
      }
      // 先落到当前曲目的文件名，元数据解析完成后再覆盖
      this.engine.setMetadata(AudioPlayerPage.fallbackMetadata(item.name));
      const metadata: AudioMetadata = this.usedStream
        ? await this.readStreamMetadata(source, item, playable)
        : await AudioEngine.readMetadata(playable, item.name);
      if (token !== this.loadToken) {
        return;
      }
      this.originalMetadata = metadata;
      const merged: AudioMetadata = await this.applyTagOverride(item.path, metadata);
      if (token !== this.loadToken) {
        return;
      }
      this.engine.setMetadata(merged);
      this.engine.setLyricsLoading();
      const lyric: string | null = await LyricsRepository.search(merged.title, merged.artist);
      if (token !== this.loadToken) {
        return;
      }
      this.engine.setLyrics(lyric, lyric === null ? '暂无歌词' : null);
    } catch (err) {
      Logger.error('AudioPlayerPage', '播放失败', err as Error);
      if (token === this.loadToken) {
        this.engine.setLyrics(null, '这个媒体无法解码或格式不受支持');
      }
    }
  }

  /** 自然播放结束：按当前播放模式决定重播当前曲/顺序下一首/随机下一首 */
  private handleTrackCompleted(): void {
    if (this.playMode === AudioPlayMode.SINGLE) {
      this.engine.replay();
      return;
    }
    this.playNextByMode();
  }

  /** “下一首”在随机模式下也走随机，单曲/列表模式按顺序切歌 */
  private playNextByMode(): void {
    if (this.playMode === AudioPlayMode.SHUFFLE) {
      this.playIndex(this.randomIndex());
      return;
    }
    this.playIndex(this.audioState.playlistIndex + 1);
  }

  private randomIndex(): number {
    const total: number = this.audioState.playlist.length;
    const current: number = this.audioState.playlistIndex;
    if (total <= 1) {
      return current;
    }
    let picked: number | undefined = this.shuffleQueue.pop();
    let guard: number = 0;
    // 手动切歌后队列里可能残留当前曲，弹到非当前曲为止
    while ((picked === undefined || picked === current) && guard <= total) {
      guard++;
      if (this.shuffleQueue.length === 0) {
        this.refillShuffleQueue(current, total);
      }
      picked = this.shuffleQueue.pop();
    }
    return picked === undefined ? current : picked;
  }

  /** 生成一轮不含当前曲的随机顺序（Fisher-Yates 洗牌） */
  private refillShuffleQueue(current: number, total: number): void {
    const queue: number[] = [];
    for (let i = 0; i < total; i++) {
      if (i !== current) {
        queue.push(i);
      }
    }
    for (let i = queue.length - 1; i > 0; i--) {
      const j: number = Math.floor(Math.random() * (i + 1));
      const temp: number = queue[i];
      queue[i] = queue[j];
      queue[j] = temp;
    }
    this.shuffleQueue = queue;
  }

  private cyclePlayMode(): void {
    this.playMode = AudioPlayMode.next(this.playMode);
    // 每次进入随机模式重新洗牌，避免沿用上一轮的顺序
    this.shuffleQueue = [];
  }

  private playModeSymbol(): Resource {
    if (this.playMode === AudioPlayMode.SINGLE) {
      return Symbols.repeatOne();
    }
    if (this.playMode === AudioPlayMode.SHUFFLE) {
      return Symbols.shuffle();
    }
    return Symbols.repeat();
  }

  /** 流式音频：只读文件头尾片段解析标题/艺术家/封面，不整文件下载 */
  private async readStreamMetadata(source: FileSource, item: PlaylistItem,
    playable: PlayableMedia): Promise<AudioMetadata> {
    const fallback: AudioMetadata = AudioPlayerPage.fallbackMetadata(item.name);
    const client = await this.container.repository!.clientFor(source);
    const fileSize: number = item.size > 0 ? item.size : 0;
    const headLength: number = fileSize > 0 ? Math.min(fileSize, 512 * 1024) : 512 * 1024;
    const tailLength: number = fileSize > 0 ? Math.min(fileSize, 256 * 1024) : 0;
    try {
      const head: ArrayBuffer = await client.readRange(item.path, 0, headLength);
      let tail: ArrayBuffer = new ArrayBuffer(0);
      if (tailLength > 0 && fileSize > headLength) {
        tail = await client.readRange(item.path, fileSize - tailLength, tailLength);
      }
      return await AudioEngine.readMetadataFromParts(head, tail, fileSize, item.name);
    } catch (err) {
      Logger.warn('AudioPlayerPage', '流式元数据读取失败');
      void playable;
      return fallback;
    }
  }

  /** 把用户保存的标签覆盖到文件元数据上（空字段沿用文件原值） */
  private async applyTagOverride(path: string, meta: AudioMetadata): Promise<AudioMetadata> {
    const tag: AudioTagOverride | null = this.tagStore.find(path);
    if (tag === null) {
      return meta;
    }
    return await AudioPlayerPage.mergeMetadata(meta, tag);
  }

  private static async mergeMetadata(meta: AudioMetadata, tag: AudioTagOverride): Promise<AudioMetadata> {
    const merged: AudioMetadata = {
      title: meta.title,
      artist: meta.artist,
      album: meta.album,
      albumArtist: meta.albumArtist,
      composer: meta.composer,
      genre: meta.genre,
      date: meta.date,
      comment: meta.comment,
      albumArt: meta.albumArt
    };
    if (tag.title.length > 0) {
      merged.title = tag.title;
    }
    if (tag.artist.length > 0) {
      merged.artist = tag.artist;
    }
    if (tag.album.length > 0) {
      merged.album = tag.album;
    }
    if (tag.albumArtist.length > 0) {
      merged.albumArtist = tag.albumArtist;
    }
    if (tag.composer.length > 0) {
      merged.composer = tag.composer;
    }
    if (tag.genre.length > 0) {
      merged.genre = tag.genre;
    }
    if (tag.date.length > 0) {
      merged.date = tag.date;
    }
    if (tag.comment.length > 0) {
      merged.comment = tag.comment;
    }
    if (tag.coverPath.length > 0) {
      const loaded: LoadedImage = await ImageLoader.fromPath(tag.coverPath, 512);
      if (loaded.pixelMap !== null) {
        merged.albumArt = loaded.pixelMap;
      }
    }
    return merged;
  }

  private metadataFromState(): AudioMetadata {
    return {
      title: this.audioState.title,
      artist: this.audioState.artist,
      album: this.audioState.album,
      albumArtist: this.audioState.albumArtist,
      composer: this.audioState.composer,
      genre: this.audioState.genre,
      date: this.audioState.date,
      comment: this.audioState.comment,
      albumArt: this.audioState.albumArt
    };
  }

  private beginEdit(): void {
    this.editTitle = this.audioState.title;
    this.editArtist = this.audioState.artist;
    this.editAlbum = this.audioState.album;
    this.editAlbumArtist = this.audioState.albumArtist;
    this.editComposer = this.audioState.composer;
    this.editGenre = this.audioState.genre;
    this.editDate = this.audioState.date;
    this.editComment = this.audioState.comment;
    this.editCover = this.audioState.albumArt;
    const tag: AudioTagOverride | null = this.tagStore.find(this.currentItemPath());
    this.editCoverPath = tag === null ? '' : tag.coverPath;
    this.editing = true;
  }

  private cancelEdit(): void {
    this.editing = false;
    this.editCover = null;
    this.editCoverPath = '';
  }

  private async saveEdit(): Promise<void> {
    const path: string = this.currentItemPath();
    if (path.length === 0) {
      return;
    }
    const tag: AudioTagOverride = {
      path: path,
      title: this.editTitle.trim(),
      artist: this.editArtist.trim(),
      album: this.editAlbum.trim(),
      albumArtist: this.editAlbumArtist.trim(),
      composer: this.editComposer.trim(),
      genre: this.editGenre.trim(),
      date: this.editDate.trim(),
      comment: this.editComment.trim(),
      coverPath: this.editCoverPath
    };
    this.tagStore.save(tag);
    const base: AudioMetadata = this.originalMetadata !== null ?
      this.originalMetadata : this.metadataFromState();
    const merged: AudioMetadata = await AudioPlayerPage.mergeMetadata(base, tag);
    if (this.editCover !== null && this.editCoverPath.length > 0) {
      merged.albumArt = this.editCover;
    }
    this.engine.setMetadata(merged);
    this.editing = false;
    // 元数据变化后按新的标题/艺术家重新匹配歌词
    this.engine.setLyricsLoading();
    const lyric: string | null = await LyricsRepository.search(merged.title, merged.artist);
    this.engine.setLyrics(lyric, lyric === null ? '暂无歌词' : null);
  }

  /** 从图库选择图片作为封面，复制到应用缓存后解码显示 */
  private async pickCover(): Promise<void> {
    try {
      const options: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      options.maxSelectNumber = 1;
      const picker: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker();
      const result: photoAccessHelper.PhotoSelectResult = await picker.select(options);
      if (result.photoUris.length === 0) {
        return;
      }
      const cacheDir: string = this.container.context()?.cacheDir ?? '';
      if (cacheDir.length === 0) {
        return;
      }
      const target: string = `${cacheDir}/tag_cover_${Date.now()}.img`;
      fs.copyFileSync(result.photoUris[0], target);
      const loaded: LoadedImage = await ImageLoader.fromPath(target, 512);
      if (loaded.pixelMap === null) {
        return;
      }
      this.editCoverPath = target;
      this.editCover = loaded.pixelMap;
    } catch (err) {
      Logger.warn('AudioPlayerPage', '选择封面失败');
    }
  }

  build() {
    NavDestination() {
      Stack({ alignContent: Alignment.Bottom }) {
        Column() {
          Row({ space: 8 }) {
            Button({ type: ButtonType.Circle }) {
              SymbolGlyph(Symbols.back()).fontSize(20).fontColor([$r('app.color.text_primary')])
            }
            .width(40)
            .height(40)
            .backgroundColor($r('app.color.surface_card'))
            .onClick(() => this.stack.pop())
            Blank()
            Button({ type: ButtonType.Circle }) {
              SymbolGlyph(Symbols.info()).fontSize(20).fontColor([$r('app.color.text_primary')])
            }
            .width(40)
            .height(40)
            .padding(0)
            .backgroundColor($r('app.color.surface_card'))
            .onClick(() => {
              this.openSheet('info');
            })
            .accessibilityText('音频信息')
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 12 })

          Column({ space: 12 }) {
            if (this.audioState.albumArt !== null) {
              Image(this.audioState.albumArt)
                .width(200)
                .height(200)
                .borderRadius($r('app.float.radius_sheet'))
                .objectFit(ImageFit.Cover)
            } else {
              Column() {
                SymbolGlyph(Symbols.music())
                  .fontSize(64)
                  .fontColor([$r('app.color.brand')])
              }
              .width(200)
              .height(200)
              .borderRadius($r('app.float.radius_sheet'))
              .backgroundColor($r('app.color.brand_soft'))
              .justifyContent(FlexAlign.Center)
            }

            Column({ space: 4 }) {
              Text(this.audioState.title.length > 0 ? this.audioState.title : '加载中…')
                .fontSize(20)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.text_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.audioState.artist.length > 0 ?
                `${this.audioState.artist} · ${this.audioState.album}` : '未知艺术家')
                .fontSize(13)
                .fontColor($r('app.color.text_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Center)
            .width('100%')
          }
          .width('100%')
          .justifyContent(FlexAlign.Center)
          .padding({ top: 8 })

          // 歌曲信息与进度条之间：滚动歌词
          this.lyricsView()

          Column({ space: 8 }) {
            Slider({
              value: this.audioState.positionMs,
              min: 0,
              max: this.audioState.durationMs > 0 ? this.audioState.durationMs : 1,
              step: 1
            })
              .width('100%')
              .selectedColor($r('app.color.brand'))
              .onChange((value: number, mode: SliderChangeMode) => {
                if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
                  this.engine.seekTo(value);
                }
              })
            Row() {
              Text(Fmt.duration(this.audioState.positionMs))
                .fontSize(12)
                .fontColor($r('app.color.text_secondary'))
              Blank()
              Text(Fmt.duration(this.audioState.durationMs))
                .fontSize(12)
                .fontColor($r('app.color.text_secondary'))
            }
            .width('100%')

            Row({ space: 32 }) {
              Button({ type: ButtonType.Circle }) {
                SymbolGlyph(Symbols.previous()).fontSize(26).fontColor([$r('app.color.text_primary')])
              }
              .width(56)
              .height(56)
              .backgroundColor('#66FFFFFF')
              .border({ width: 1, color: '#99FFFFFF' })
              .shadow({ radius: 10, color: '#14000000', offsetX: 0, offsetY: 2 })
              .onClick(() => this.playIndex(this.audioState.playlistIndex - 1))
              .accessibilityText('上一首')

              Button({ type: ButtonType.Circle }) {
                SymbolGlyph(this.audioState.playing ? Symbols.pause() : Symbols.play())
                  .fontSize(30)
                  .fontColor([Color.White])
              }
              .width(72)
              .height(72)
              .backgroundColor($r('app.color.brand'))
              .border({ width: 1, color: '#66FFFFFF' })
              .shadow({ radius: 16, color: '#33000000', offsetX: 0, offsetY: 4 })
              .onClick(() => {
                this.engine.toggle();
              })

              Button({ type: ButtonType.Circle }) {
                SymbolGlyph(Symbols.next()).fontSize(26).fontColor([$r('app.color.text_primary')])
              }
              .width(56)
              .height(56)
              .backgroundColor('#66FFFFFF')
              .border({ width: 1, color: '#99FFFFFF' })
              .shadow({ radius: 10, color: '#14000000', offsetX: 0, offsetY: 2 })
              .onClick(() => this.playNextByMode())
              .accessibilityText('下一首')
            }
            .justifyContent(FlexAlign.Center)
            .width('100%')

            Row({ space: 12 }) {
              Button(this.speedLabel)
                .height(34)
                .backgroundColor('#66FFFFFF')
                .border({ width: 1, color: '#99FFFFFF' })
                .borderRadius(17)
                .fontColor($r('app.color.text_primary'))
                .fontSize(13)
                .bindMenu(this.speedMenu())
              Button('列表')
                .height(34)
                .backgroundColor('#66FFFFFF')
                .border({ width: 1, color: '#99FFFFFF' })
                .borderRadius(17)
                .fontColor($r('app.color.text_primary'))
                .fontSize(13)
                .onClick(() => {
                  this.openSheet('playlist');
                })
              Button({ type: ButtonType.Circle }) {
                SymbolGlyph(this.playModeSymbol())
                  .fontSize(18)
                  .fontColor([$r('app.color.text_primary')])
              }
              .width(34)
              .height(34)
              .backgroundColor('#66FFFFFF')
              .border({ width: 1, color: '#99FFFFFF' })
              .onClick(() => {
                this.cyclePlayMode();
              })
              .accessibilityText(`播放模式：${AudioPlayMode.label(this.playMode)}`)
            }
            .justifyContent(FlexAlign.Center)
            .width('100%')
          }
          .width('94%')
          .padding({ left: 16, right: 16, top: 10, bottom: 14 })
          // 液态玻璃底部工具栏
          .backgroundEffect({
            radius: 30,
            saturation: 1.25,
            brightness: 1.06,
            color: '#59FFFFFF',
            adaptiveColor: AdaptiveColor.AVERAGE
          })
          .borderRadius(24)
          .border({ width: 1, color: '#80FFFFFF' })
          .shadow({ radius: 22, color: '#1F000000', offsetX: 0, offsetY: 6 })
          .margin({ bottom: 12 })
        }
        .width('100%')
        .height('100%')
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.surface'))
      .onKeyEvent((event: KeyEvent) => {
        if (event.type !== KeyType.Down) {
          return;
        }
        const code: number = event.keyCode;
        if (code === KeyCode.KEYCODE_SPACE || code === KeyCode.KEYCODE_MEDIA_PLAY_PAUSE ||
          code === KeyCode.KEYCODE_ENTER || code === KeyCode.KEYCODE_DPAD_CENTER) {
          this.engine.toggle();
          return;
        }
        if (code === KeyCode.KEYCODE_DPAD_LEFT || code === KeyCode.KEYCODE_DPAD_UP) {
          this.playIndex(this.audioState.playlistIndex - 1);
          return;
        }
        if (code === KeyCode.KEYCODE_DPAD_RIGHT || code === KeyCode.KEYCODE_DPAD_DOWN) {
          this.playNextByMode();
        }
      })
    }
    .hideTitleBar(true)
    .backgroundColor($r('app.color.surface'))
    .bindSheet(this.sheetVisible(), this.audioSheet(), {
      height: 600,
      dragBar: true,
      showClose: false,
      backgroundColor: $r('app.color.surface'),
      onDisappear: () => {
        this.openSheet('none');
      }
    })
    .onBackPressed((): boolean => false)
  }

  private plainLyricsText(): string {
    return LyricsRepository.plainText(this.audioState.lyrics ?? '');
  }

  @Builder
  lyricsView() {
    Column() {
      if (this.audioState.lyricsLoading) {
        Row({ space: 8 }) {
          LoadingProgress().width(20).height(20).color($r('app.color.brand'))
          Text('歌词加载中…')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
        }
      } else if (this.lyricsSynced && this.lyricLines.length > 0) {
        List({ space: 0, scroller: this.lyricScroller }) {
          ForEach(this.lyricLines, (line: LyricLine, index: number) => {
            ListItem() {
              Text(line.text)
                .fontSize(index === this.lyricIndex ? 17 : 15)
                .fontWeight(index === this.lyricIndex ? FontWeight.Medium : FontWeight.Normal)
                .fontColor(index === this.lyricIndex ? $r('app.color.brand') :
                  $r('app.color.text_secondary'))
                .opacity(index === this.lyricIndex ? 1 : 0.6)
                .textAlign(TextAlign.Center)
                .width('100%')
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .width('100%')
            .padding({ top: 6, bottom: 6 })
          }, (line: LyricLine, index: number) => `${line.timeMs}_${index}`)
        }
        .width('100%')
        .height('100%')
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.None)
      } else if (this.lyricLines.length > 0) {
        Scroll() {
          Text(this.plainLyricsText())
            .fontSize(14)
            .fontColor($r('app.color.text_secondary'))
            .lineHeight(24)
            .textAlign(TextAlign.Center)
            .width('100%')
        }
        .width('100%')
        .height('100%')
        .align(Alignment.Top)
        .scrollBar(BarState.Off)
      } else {
        Text(this.audioState.lyricsError !== null ? this.audioState.lyricsError : '暂无歌词')
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .textAlign(TextAlign.Center)
          .width('100%')
      }
    }
    .layoutWeight(1)
    .width('100%')
    .padding({ left: 28, right: 28, top: 8, bottom: 8 })
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  speedMenu() {
    Menu() {
      ForEach(PlaybackSpeeds.LIST, (speed: number) => {
        MenuItem({ content: PlaybackSpeeds.label(speed) })
          .onClick(() => this.engine.setSpeed(speed))
      }, (speed: number) => `sp${speed}`)
    }
  }

  private sheetVisible(): boolean {
    return this.sheetMode !== 'none';
  }

  private openSheet(mode: string): void {
    this.sheetMode = mode;
    if (mode === 'playlist') {
      this.scrollPlaylistToCurrent();
    }
  }

  @Builder
  audioSheet() {
    if (this.sheetMode === 'playlist') {
      this.playlistSheet()
    } else if (this.sheetMode === 'info') {
      this.infoSheet()
    } else {
      Column() {
        Text('')
      }
      .width('100%')
      .height(1)
    }
  }

  @Builder
  infoSheet() {
    Column({ space: 12 }) {
      Row() {
        Text(this.editing ? '编辑音频信息' : '音频信息')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
        Blank()
        if (!this.editing) {
          Button('编辑')
            .height(30)
            .fontSize(13)
            .backgroundColor($r('app.color.surface_card'))
            .fontColor($r('app.color.brand'))
            .onClick(() => this.beginEdit())
        } else {
          Button('取消')
            .height(30)
            .fontSize(13)
            .backgroundColor($r('app.color.surface_card'))
            .fontColor($r('app.color.text_secondary'))
            .onClick(() => this.cancelEdit())
        }
      }
      .width('100%')

      if (this.editing) {
        Scroll() {
          Column({ space: 10 }) {
            Row({ space: 12 }) {
              if (this.editCover !== null) {
                Image(this.editCover)
                  .width(64)
                  .height(64)
                  .borderRadius($r('app.float.radius_small'))
                  .objectFit(ImageFit.Cover)
              } else {
                Column() {
                  SymbolGlyph(Symbols.music())
                    .fontSize(28)
                    .fontColor([$r('app.color.brand')])
                }
                .width(64)
                .height(64)
                .borderRadius($r('app.float.radius_small'))
                .backgroundColor($r('app.color.brand_soft'))
                .justifyContent(FlexAlign.Center)
              }
              Button('更换封面')
                .height(32)
                .fontSize(13)
                .backgroundColor($r('app.color.surface_card'))
                .fontColor($r('app.color.text_primary'))
                .onClick(() => {
                  this.pickCover();
                })
            }
            .width('100%')

            this.editField({
              label: '标题',
              value: this.editTitle,
              onChange: (value: string) => {
                this.editTitle = value;
              }
            })
            this.editField({
              label: '艺术家',
              value: this.editArtist,
              onChange: (value: string) => {
                this.editArtist = value;
              }
            })
            this.editField({
              label: '专辑',
              value: this.editAlbum,
              onChange: (value: string) => {
                this.editAlbum = value;
              }
            })
            this.editField({
              label: '专辑艺术家',
              value: this.editAlbumArtist,
              onChange: (value: string) => {
                this.editAlbumArtist = value;
              }
            })
            this.editField({
              label: '作曲',
              value: this.editComposer,
              onChange: (value: string) => {
                this.editComposer = value;
              }
            })
            this.editField({
              label: '流派',
              value: this.editGenre,
              onChange: (value: string) => {
                this.editGenre = value;
              }
            })
            this.editField({
              label: '年份',
              value: this.editDate,
              onChange: (value: string) => {
                this.editDate = value;
              }
            })
            this.editField({
              label: '备注',
              value: this.editComment,
              onChange: (value: string) => {
                this.editComment = value;
              }
            })

            Button('保存')
              .width('100%')
              .height(38)
              .backgroundColor($r('app.color.brand'))
              .fontColor(Color.White)
              .onClick(() => {
                this.saveEdit();
              })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .layoutWeight(1)
        .width('100%')
        .align(Alignment.Top)
        .scrollBar(BarState.Off)
      } else {
        Scroll() {
          Column({ space: 8 }) {
            this.infoRow('标题', this.audioState.title.length > 0 ? this.audioState.title : this.param.name)
            this.infoRow('艺术家', this.audioState.artist.length > 0 ? this.audioState.artist : '未知')
            this.infoRow('专辑', this.audioState.album.length > 0 ? this.audioState.album : '未知')
            if (this.audioState.albumArtist.length > 0) {
              this.infoRow('专辑艺术家', this.audioState.albumArtist)
            }
            if (this.audioState.composer.length > 0) {
              this.infoRow('作曲', this.audioState.composer)
            }
            if (this.audioState.genre.length > 0) {
              this.infoRow('流派', this.audioState.genre)
            }
            if (this.audioState.date.length > 0) {
              this.infoRow('年份', this.audioState.date)
            }
            if (this.audioState.comment.length > 0) {
              this.infoRow('备注', this.audioState.comment)
            }
            this.infoRow('时长', Fmt.duration(this.audioState.durationMs))
            this.infoRow('大小', Fmt.size(this.infoSize > 0 ? this.infoSize : this.param.size))
            this.infoRow('格式', this.infoFormat.length > 0 ? this.infoFormat : '未知')
            this.infoRow('路径', this.currentItemPath())
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .layoutWeight(1)
        .width('100%')
        .align(Alignment.Top)
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .height('100%')
    .padding(16)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  editField($$: AudioEditField) {
    Column({ space: 4 }) {
      Text($$.label)
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
      TextInput({ text: $$.value, placeholder: $$.label })
        .height(38)
        .fontSize(14)
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius($r('app.float.radius_small'))
        .onChange((input: string) => {
          $$.onChange(input);
        })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  infoRow(label: string, value: string) {
    Column({ space: 4 }) {
      Text(label)
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
      Text(value)
        .fontSize(14)
        .fontColor($r('app.color.text_primary'))
        .width('100%')
        .copyOption(CopyOptions.LocalDevice)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding(12)
    .backgroundColor($r('app.color.surface_card'))
    .borderRadius($r('app.float.radius_small'))
  }

  @Builder
  playlistSheet() {
    Column({ space: 8 }) {
      Text('播放列表')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .width('100%')
      List({ space: 4, scroller: this.playlistScroller }) {
        ForEach(this.audioState.playlist, (item: PlaylistItem, index: number) => {
          ListItem() {
            Row({ space: 8 }) {
              Text(`${index + 1}`)
                .fontSize(12)
                .fontColor(index === this.audioState.playlistIndex ? $r('app.color.brand') :
                  $r('app.color.text_secondary'))
                .width(24)
              Text(item.name)
                .fontSize(14)
                .fontColor(index === this.audioState.playlistIndex ? $r('app.color.brand') :
                  $r('app.color.text_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
            .width('100%')
            .padding(10)
            .borderRadius($r('app.float.radius_small'))
            .backgroundColor(index === this.audioState.playlistIndex ? $r('app.color.brand_soft') :
              Color.Transparent)
            .onClick(() => {
              this.openSheet('none');
              this.playIndex(index);
            })
          }
        }, (item: PlaylistItem, index: number) => `${item.path}_${index}`)
      }
      .layoutWeight(1)
      .width('100%')
      .onAppear(() => {
        this.scrollPlaylistToCurrent();
      })
    }
    .width('100%')
    .padding(16)
    .alignItems(HorizontalAlign.Start)
  }

  private scrollPlaylistToCurrent(): void {
    const index: number = this.audioState.playlistIndex;
    if (index < 0) {
      return;
    }
    // 等 Sheet 内的 List 完成布局后再定位到当前播放项
    setTimeout(() => {
      try {
        this.playlistScroller.scrollToIndex(index, false, ScrollAlign.CENTER);
      } catch (err) {
        Logger.warn('AudioPlayerPage', '播放列表定位失败');
      }
    }, 60);
  }

}
