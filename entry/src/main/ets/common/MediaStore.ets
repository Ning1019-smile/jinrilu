import { fileIo } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { common } from '@kit.AbilityKit';
import { Db } from './Db';

// 文件类型嗅探结果
interface SniffResult {
  ext: string;
  kind: number;
}

// 照片/视频文件操作：从系统相册选择后复制进应用沙箱（filesDir/media/），
// 其他应用不可见，不上传任何数据
export class MediaStore {
  // 从相册选择（照片+视频混合，最多9个），返回新增数量；用户取消返回 null
  static async pickAndSave(context: common.Context, date: string): Promise<number | null> {
    const p = new photoAccessHelper.PhotoViewPicker();
    const opts: photoAccessHelper.PhotoSelectOptions = {
      MIMEType: photoAccessHelper.PhotoViewMIMETypes.IMAGE_VIDEO_TYPE,
      maxSelectNumber: 9
    };
    const res: photoAccessHelper.PhotoSelectResult = await p.select(opts);
    if (res.photoUris === undefined || res.photoUris.length === 0) {
      return null;
    }
    let added = 0;
    for (let i = 0; i < res.photoUris.length; i++) {
      const ok = await MediaStore.copyOne(context, date, res.photoUris[i]);
      if (ok) {
        added += 1;
      }
    }
    return added;
  }

  // 复制单个文件进沙箱并入库
  private static async copyOne(context: common.Context, date: string, uri: string): Promise<boolean> {
    let src: fileIo.File | null = null;
    let dst: fileIo.File | null = null;
    try {
      src = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
      // 嗅探文件头判定类型与扩展名
      const head = new ArrayBuffer(12);
      fileIo.readSync(src.fd, head);
      const sniff = MediaStore.sniff(new Uint8Array(head));
      const monthDir: string = date.substring(0, 7);
      const dir: string = context.filesDir + '/media/' + monthDir;
      if (!fileIo.accessSync(dir)) {
        fileIo.mkdirSync(dir, true);
      }
      const fname: string = 'm_' + Date.now().toString() + '_' + Math.floor(Math.random() * 900 + 100).toString() + sniff.ext;
      dst = fileIo.openSync(dir + '/' + fname, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      fileIo.copyFileSync(src.fd, dst.fd);
      const rel: string = 'media/' + monthDir + '/' + fname;
      await Db.insertMedia(date, rel, sniff.kind);
      return true;
    } catch (err) {
      return false;
    } finally {
      if (src !== null) {
        fileIo.closeSync(src.fd);
      }
      if (dst !== null) {
        fileIo.closeSync(dst.fd);
      }
    }
  }

  // 文件头：FFD8=jpg / 8950=png / ftyp品牌=isom类视频或heic图
  private static sniff(b: Uint8Array): SniffResult {
    if (b.length >= 3 && b[0] === 0xFF && b[1] === 0xD8 && b[2] === 0xFF) {
      const r: SniffResult = { ext: '.jpg', kind: 0 };
      return r;
    }
    if (b.length >= 4 && b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4E && b[3] === 0x47) {
      const r: SniffResult = { ext: '.png', kind: 0 };
      return r;
    }
    if (b.length >= 8 && b[4] === 0x66 && b[5] === 0x74 && b[6] === 0x79 && b[7] === 0x70) {
      // 'ftyp' at offset 4：看品牌（offset 8-12）
      let brand: string = '';
      for (let i = 8; i < 12 && i < b.length; i++) {
        brand += String.fromCharCode(b[i]);
      }
      const lower = brand.toLowerCase();
      if (lower.indexOf('hei') >= 0 || lower.indexOf('mif1') >= 0 || lower.indexOf('mif2') >= 0) {
        const r: SniffResult = { ext: '.heic', kind: 0 };
        return r;
      }
      const r: SniffResult = { ext: '.mp4', kind: 1 };
      return r;
    }
    const r: SniffResult = { ext: '.jpg', kind: 0 };
    return r;
  }

  // 沙箱内完整路径
  static fullPath(context: common.Context, rel: string): string {
    return context.filesDir + '/' + rel;
  }

  // 文件名（路径最后一段）
  static baseName(rel: string): string {
    const idx = rel.lastIndexOf('/');
    return idx >= 0 ? rel.substring(idx + 1) : rel;
  }

  // 删除沙箱文件（不存在则忽略）
  static removeFile(context: common.Context, rel: string): void {
    try {
      const full: string = MediaStore.fullPath(context, rel);
      if (fileIo.accessSync(full)) {
        fileIo.unlinkSync(full);
      }
    } catch (err) {
      // 文件已不在，忽略
    }
  }
}
