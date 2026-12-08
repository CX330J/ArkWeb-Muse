/**
 * WebNativeBridges.test.ets — local Hypium unit tests for the Phase 2B native
 * bridge pure helpers. Covers the Bowen regression fixes:
 *   - buildSafeDownloadPath: separator, traversal, illegal chars, fallback
 *     (B2) and the 120-char cap.
 *   - classifyFileChooserRoute: capture→CAMERA, image/* / video/*→
 *     PHOTO_PICKER, .pdf / empty→DOCUMENT_PICKER.
 *   - WebPermissionCoordinator: origin normalization + per-origin isolation
 *     (granting https://muse.ai never grants https://other.example).
 *   - mapWebResourcesToOhosPermissions: audio/video web resource mapping.
 */
import { describe, it, expect } from '@ohos/hypium';
import {
  buildSafeDownloadPath,
  sanitizeDownloadFileName
} from '../../../main/ets/web/WebDownloadService';
import {
  classifyFileChooserRoute,
  FileChooserRoute
} from '../../../main/ets/web/WebFileChooser';
import {
  WebPermissionCoordinator,
  mapWebResourcesToOhosPermissions,
  normalizeOriginKey,
  PERM_CAMERA,
  PERM_MICROPHONE,
  WEB_RESOURCE_AUDIO_CAPTURE,
  WEB_RESOURCE_VIDEO_CAPTURE
} from '../../../main/ets/web/WebPermissions';
import { classifyContextMenu, ContextMenuKind } from '../../../main/ets/web/WebContextMenu';

export default function webNativeBridgesTest() {
  describe('webNativeBridges', () => {

    // ---------- buildSafeDownloadPath (B2) ----------

    it('downloadPathAddsSeparator', 0, () => {
      const path: string = buildSafeDownloadPath('/data/cache', 'report.pdf');
      // Bowen bug B2 was `${defaultDir}${fileName}` → missing '/'.
      expect(path.startsWith('/data/cache/web_download/')).assertTrue();
      expect(path.endsWith('report.pdf')).assertTrue();
    });

    it('downloadPathStripsTraversal', 0, () => {
      const path: string = buildSafeDownloadPath('/data/cache', '../../etc/passwd.pdf');
      expect(path.includes('..')).assertFalse();
      expect(path.startsWith('/data/cache/web_download/')).assertTrue();
      // No path escape outside the web_download directory.
      expect(path.indexOf('/etc/')).assertEqual(-1);
    });

    it('downloadPathStripsIllegalChars', 0, () => {
      const path: string = buildSafeDownloadPath('/data/cache', 'my:file*?.pdf');
      const tail: string = path.substring('/data/cache/web_download/'.length);
      expect(tail.includes(':')).assertFalse();
      expect(tail.includes('*')).assertFalse();
      expect(tail.includes('?')).assertFalse();
      expect(tail.endsWith('.pdf')).assertTrue();
    });

    it('downloadPathFallsBackOnEmptyName', 0, () => {
      const withExt: string = buildSafeDownloadPath('/data/cache', '', 'pdf');
      const noExt: string = buildSafeDownloadPath('/data/cache', '', undefined);
      expect(withExt.startsWith('/data/cache/web_download/download_')).assertTrue();
      expect(withExt.endsWith('.pdf')).assertTrue();
      expect(noExt.endsWith('.bin')).assertTrue();
    });

    it('downloadPathCapsLengthPreservingExtension', 0, () => {
      const longName: string = 'a'.repeat(200) + '.pdf';
      const safe: string = sanitizeDownloadFileName(longName, undefined);
      expect(safe.length <= 120).assertTrue();
      expect(safe.endsWith('.pdf')).assertTrue();
    });

    it('downloadPathSanitizesBackslashAndColons', 0, () => {
      const safe: string = sanitizeDownloadFileName('C:\\evil\\path\\file.pdf', undefined);
      expect(safe.includes('\\')).assertFalse();
      expect(safe.includes(':')).assertFalse();
      expect(safe.endsWith('file.pdf')).assertTrue();
    });

    // ---------- classifyFileChooserRoute ----------

    it('fileChooserCaptureRoutesToCamera', 0, () => {
      expect(classifyFileChooserRoute(['image/*'], true)).assertEqual(FileChooserRoute.CAMERA);
      expect(classifyFileChooserRoute([], true)).assertEqual(FileChooserRoute.CAMERA);
    });

    it('fileChooserImageMimeRoutesToPhotoPicker', 0, () => {
      expect(classifyFileChooserRoute(['image/*'], false)).assertEqual(FileChooserRoute.PHOTO_PICKER);
      expect(classifyFileChooserRoute(['image/png'], false)).assertEqual(FileChooserRoute.PHOTO_PICKER);
    });

    it('fileChooserVideoMimeRoutesToPhotoPicker', 0, () => {
      expect(classifyFileChooserRoute(['video/*'], false)).assertEqual(FileChooserRoute.PHOTO_PICKER);
      expect(classifyFileChooserRoute(['video/mp4'], false)).assertEqual(FileChooserRoute.PHOTO_PICKER);
    });

    it('fileChooserPdfAndEmptyRouteToDocumentPicker', 0, () => {
      expect(classifyFileChooserRoute(['.pdf'], false)).assertEqual(FileChooserRoute.DOCUMENT_PICKER);
      expect(classifyFileChooserRoute([], false)).assertEqual(FileChooserRoute.DOCUMENT_PICKER);
      expect(classifyFileChooserRoute(['application/pdf'], false))
        .assertEqual(FileChooserRoute.DOCUMENT_PICKER);
    });

    it('fileChooserMixedMediaWithDocumentRoutesToDocumentPicker', 0, () => {
      // image + a non-media type: the photo picker cannot show the document,
      // so the conservative route is the document picker.
      expect(classifyFileChooserRoute(['image/png', '.pdf'], false))
        .assertEqual(FileChooserRoute.DOCUMENT_PICKER);
    });

    it('fileChooserImageExtensionRoutesToPhotoPicker', 0, () => {
      expect(classifyFileChooserRoute(['.png'], false)).assertEqual(FileChooserRoute.PHOTO_PICKER);
      expect(classifyFileChooserRoute(['.jpg', '.webp'], false)).assertEqual(FileChooserRoute.PHOTO_PICKER);
    });

    // ---------- WebPermissionCoordinator ----------

    it('originNormalization', 0, () => {
      expect(normalizeOriginKey('  https://Muse.AI/  ')).assertEqual('https://muse.ai');
      expect(normalizeOriginKey('https://muse.ai///')).assertEqual('https://muse.ai');
      expect(normalizeOriginKey('')).assertEqual('');
    });

    it('permissionGrantIsPerOrigin', 0, () => {
      const coordinator: WebPermissionCoordinator = new WebPermissionCoordinator();
      coordinator.grantForOrigin('https://muse.ai', [PERM_CAMERA]);
      // Granted origin → granted.
      expect(coordinator.isOriginGranted('https://muse.ai', PERM_CAMERA)).assertTrue();
      // Bowen defect: granting one origin must NEVER auto-grant another.
      expect(coordinator.isOriginGranted('https://other.example', PERM_CAMERA)).assertFalse();
      // …and not the other permission either.
      expect(coordinator.isOriginGranted('https://muse.ai', PERM_MICROPHONE)).assertFalse();
    });

    it('permissionNormalizationAppliesToLookups', 0, () => {
      const coordinator: WebPermissionCoordinator = new WebPermissionCoordinator();
      coordinator.grantForOrigin('https://muse.ai/', [PERM_MICROPHONE]);
      expect(coordinator.isOriginGranted('HTTPS://MUSE.AI', PERM_MICROPHONE)).assertTrue();
    });

    it('permissionResetSessionGrantsClearsEverything', 0, () => {
      const coordinator: WebPermissionCoordinator = new WebPermissionCoordinator();
      coordinator.grantForOrigin('https://muse.ai', [PERM_CAMERA, PERM_MICROPHONE]);
      coordinator.resetSessionGrants();
      expect(coordinator.isOriginGranted('https://muse.ai', PERM_CAMERA)).assertFalse();
      expect(coordinator.isOriginGranted('https://muse.ai', PERM_MICROPHONE)).assertFalse();
    });

    it('permissionGrantOnEmptyOriginIsIgnored', 0, () => {
      const coordinator: WebPermissionCoordinator = new WebPermissionCoordinator();
      coordinator.grantForOrigin('', [PERM_CAMERA]);
      expect(coordinator.isOriginGranted('', PERM_CAMERA)).assertFalse();
    });

    // ---------- mapWebResourcesToOhosPermissions ----------

    it('webResourceMappingAudio', 0, () => {
      const mapped: Array<string> = mapWebResourcesToOhosPermissions([WEB_RESOURCE_AUDIO_CAPTURE]);
      expect(mapped.length).assertEqual(1);
      expect(mapped[0]).assertEqual(PERM_MICROPHONE);
    });

    it('webResourceMappingVideo', 0, () => {
      const mapped: Array<string> = mapWebResourcesToOhosPermissions([WEB_RESOURCE_VIDEO_CAPTURE]);
      expect(mapped.length).assertEqual(1);
      expect(mapped[0]).assertEqual(PERM_CAMERA);
    });

    it('webResourceMappingBothAndDedup', 0, () => {
      const both: Array<string> = mapWebResourcesToOhosPermissions([
        WEB_RESOURCE_VIDEO_CAPTURE,
        WEB_RESOURCE_VIDEO_CAPTURE,
        WEB_RESOURCE_AUDIO_CAPTURE
      ]);
      expect(both.length).assertEqual(2);
      expect(both.includes(PERM_CAMERA)).assertTrue();
      expect(both.includes(PERM_MICROPHONE)).assertTrue();
    });

    it('webResourceMappingUnknownFiltered', 0, () => {
      const mapped: Array<string> = mapWebResourcesToOhosPermissions(['TYPE_UNKNOWN_RESOURCE']);
      expect(mapped.length).assertEqual(0);
      expect(mapWebResourcesToOhosPermissions([]).length).assertEqual(0);
    });

    // ---------- classifyContextMenu (pure precedence checks) ----------

    it('contextMenuKindValues', 0, () => {
      expect(ContextMenuKind.NONE).assertEqual(0);
      expect(ContextMenuKind.IMAGE).assertEqual(1);
      expect(ContextMenuKind.LINK).assertEqual(2);
      expect(ContextMenuKind.EDITABLE).assertEqual(3);
      expect(ContextMenuKind.SELECTION).assertEqual(4);
    });
  });
}
