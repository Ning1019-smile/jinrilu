import { picker, fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import zlib from '@ohos.zlib';
import { Db } from './Db';
import { MediaStore } from './MediaStore';
import { BackupRecord, BackupMediaEntry, RecordItem, MediaItem } from './Types';
import { todayStr } from './DateUtil';

interface BackupFile {
  app: string;
  version: number;
  exported_at: string;
  records: Array<BackupRecord>;
  media?: Array<BackupMediaEntry>;
}

export interface ImportResult {
  added: number;
  skipped: number;
  media: number;
}

export interface ExportInfo {
  records: number;
  media: number;
}

// 备份与恢复：v2 为 zip 包（data.json + media/ 目录，含照片视频）；
// v1 纯 JSON 仍可导入（只恢复文字记录）
export class Backup {
  // 导出全部数据，用户取消返回 null
  static async exportAll(ctx: common.Context): Promise<ExportInfo | null> {
    const docPicker = new picker.DocumentViewPicker();
    const opts = new picker.DocumentSaveOptions();
    opts.newFileNames = ['日记备份_' + todayStr() + '.zip'];
    const uris: Array<string> = await docPicker.save(opts);
    if (uris === undefined || uris.length === 0) {
      return null;
    }

    const tmpDir: string = ctx.cacheDir + '/bk_' + Date.now().toString();
    const mediaDir: string = tmpDir + '/media';
    const zipPath: string = ctx.cacheDir + '/bk_out.zip';
    try {
      fileIo.mkdirSync(mediaDir, true);
      const raw: Array<BackupRecord> = await Db.getAllRaw();
      const media: Array<MediaItem> = await Db.getAllMedia();
      const entries: Array<BackupMediaEntry> = [];
      for (let i = 0; i < media.length; i++) {
        const fname: string = MediaStore.baseName(media[i].path);
        const src: string = MediaStore.fullPath(ctx, media[i].path);
        if (fileIo.accessSync(src)) {
          fileIo.copyFileSync(src, mediaDir + '/' + fname);
          const e: BackupMediaEntry = { date: media[i].date, fname: fname, kind: media[i].kind };
          entries.push(e);
        }
      }
      const data: BackupFile = {
        app: 'diary',
        version: 2,
        exported_at: todayStr(),
        records: raw,
        media: entries
      };
      const jsonFile = fileIo.openSync(tmpDir + '/data.json', fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(jsonFile.fd, JSON.stringify(data));
      fileIo.closeSync(jsonFile.fd);

      const zOpts: zlib.Options = { level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION };
      await zlib.compressFile(tmpDir, zipPath, zOpts);

      // zip 写入用户选择的位置
      const zf = fileIo.openSync(zipPath, fileIo.OpenMode.READ_ONLY);
      const zst = fileIo.statSync(zf.fd);
      const zbuf = new ArrayBuffer(zst.size);
      fileIo.readSync(zf.fd, zbuf);
      fileIo.closeSync(zf.fd);
      const out = fileIo.openSync(uris[0], fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(out.fd, zbuf);
      fileIo.closeSync(out.fd);
      return { records: raw.length, media: entries.length };
    } finally {
      Backup.rmDir(tmpDir);
      try {
        if (fileIo.accessSync(zipPath)) {
          fileIo.unlinkSync(zipPath);
        }
      } catch (err) {
        // 忽略
      }
    }
  }

  // 从备份文件导入（去重合并），用户取消返回 null；支持 v1 json / v2 zip
  static async importMerge(ctx: common.Context): Promise<ImportResult | null> {
    const docPicker = new picker.DocumentViewPicker();
    const uris: Array<string> = await docPicker.select(new picker.DocumentSelectOptions());
    if (uris === undefined || uris.length === 0) {
      return null;
    }
    const uri: string = uris[0];
    if (uri.toLowerCase().endsWith('.json')) {
      return Backup.importLegacyJson(uri);
    }
    return Backup.importZip(ctx, uri);
  }

  // v1：纯 JSON（只有文字记录）
  private static async importLegacyJson(uri: string): Promise<ImportResult | null> {
    const text: string = Backup.readText(uri);
    const data = JSON.parse(text) as BackupFile;
    if (data.records === undefined || data.records === null) {
      throw new Error('bad backup file');
    }
    const res: ImportResult = { added: 0, skipped: 0, media: 0 };
    await Backup.mergeRecords(data.records, res);
    return res;
  }

  // v2：zip 包（记录 + 照片视频）
  private static async importZip(ctx: common.Context, uri: string): Promise<ImportResult | null> {
    const zipPath: string = ctx.cacheDir + '/bk_in.zip';
    const destDir: string = ctx.cacheDir + '/bk_in_' + Date.now().toString();
    try {
      const src = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
      const dst = fileIo.openSync(zipPath, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      fileIo.copyFileSync(src.fd, dst.fd);
      fileIo.closeSync(src.fd);
      fileIo.closeSync(dst.fd);

      await zlib.decompressFile(zipPath, destDir);

      const text: string = Backup.readText(destDir + '/data.json');
      const data = JSON.parse(text) as BackupFile;
      if (data.records === undefined || data.records === null) {
        throw new Error('bad backup file');
      }
      const res: ImportResult = { added: 0, skipped: 0, media: 0 };
      await Backup.mergeRecords(data.records, res);

      // 照片/视频：复制回沙箱并入库
      if (data.media !== undefined && data.media !== null) {
        for (let i = 0; i < data.media.length; i++) {
          const m = data.media[i];
          const srcFile: string = destDir + '/media/' + m.fname;
          if (!fileIo.accessSync(srcFile)) {
            continue;
          }
          const dup: boolean = await Db.mediaExists(m.date, m.fname);
          if (dup) {
            continue;
          }
          const monthDir: string = m.date.substring(0, 7);
          const dir: string = ctx.filesDir + '/media/' + monthDir;
          if (!fileIo.accessSync(dir)) {
            fileIo.mkdirSync(dir, true);
          }
          fileIo.copyFileSync(srcFile, dir + '/' + m.fname);
          await Db.insertMedia(m.date, 'media/' + monthDir + '/' + m.fname, m.kind);
          res.media += 1;
        }
      }
      return res;
    } finally {
      Backup.rmDir(destDir);
      try {
        if (fileIo.accessSync(zipPath)) {
          fileIo.unlinkSync(zipPath);
        }
      } catch (err) {
        // 忽略
      }
    }
  }

  private static async mergeRecords(records: Array<BackupRecord>, res: ImportResult): Promise<void> {
    const base: number = Date.now();
    for (let i = 0; i < records.length; i++) {
      const r = records[i];
      const dup: boolean = await Db.recordExists(r.date, r.type, r.content, r.amount);
      if (dup) {
        res.skipped += 1;
      } else {
        const it: RecordItem = { id: 0, date: r.date, type: r.type, content: r.content, amount: r.amount };
        await Db.insertRecord(it, base + i);
        res.added += 1;
      }
    }
  }

  private static readText(uri: string): string {
    const file = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
    const stat = fileIo.statSync(file.fd);
    const buf = new ArrayBuffer(stat.size);
    fileIo.readSync(file.fd, buf);
    fileIo.closeSync(file.fd);
    return util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf));
  }

  private static rmDir(path: string): void {
    try {
      if (fileIo.accessSync(path)) {
        fileIo.rmdirSync(path);
      }
    } catch (err) {
      // 忽略
    }
  }
}
