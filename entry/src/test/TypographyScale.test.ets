/** Canonical text roles shared by the capsule, sheet and tabs. */
import { describe, it, expect } from '@ohos/hypium';
import {
  BADGE, CAPTION, BODY, TITLE_ROW, TITLE_SECTION, TITLE_SHEET,
  BUTTON_PRIMARY, BUTTON_COMPACT, SEGMENT_LABEL, FONT_BODY, FONT_ICON,
  TYPOGRAPHY_SCALE, fontTierIndex, isCanonicalFontSize
} from '../main/ets/ui/theme/DesignTokens';

export default function typographyScaleTest() {
  describe('typographyScale', () => {
    it('exposesTheSixCanonicalSteps', 0, () => {
      expect(BADGE).assertEqual(11);
      expect(CAPTION).assertEqual(12);
      expect(BODY).assertEqual(13);
      expect(TITLE_ROW).assertEqual(14);
      expect(TITLE_SECTION).assertEqual(15);
      expect(TITLE_SHEET).assertEqual(18);
    });

    it('preservesTheShellAndControlRoles', 0, () => {
      expect(FONT_BODY).assertEqual(TITLE_SECTION);
      expect(BUTTON_COMPACT).assertEqual(CAPTION);
      expect(SEGMENT_LABEL).assertEqual(BODY);
      expect(BUTTON_PRIMARY).assertEqual(TITLE_ROW);
      expect(isCanonicalFontSize(FONT_ICON)).assertFalse();
    });

    it('scaleIsStrictlyAscending', 0, () => {
      expect(TYPOGRAPHY_SCALE.length).assertEqual(6);
      for (let i = 1; i < TYPOGRAPHY_SCALE.length; i++) {
        expect(TYPOGRAPHY_SCALE[i] > TYPOGRAPHY_SCALE[i - 1]).assertTrue();
      }
    });

    it('scaleHasNoDuplicateSteps', 0, () => {
      for (let i = 0; i < TYPOGRAPHY_SCALE.length; i++) {
        for (let j = i + 1; j < TYPOGRAPHY_SCALE.length; j++) {
          expect(TYPOGRAPHY_SCALE[i] === TYPOGRAPHY_SCALE[j]).assertFalse();
        }
      }
    });

    it('scaleMatchesTheExportedTokens', 0, () => {
      expect(TYPOGRAPHY_SCALE[0]).assertEqual(BADGE);
      expect(TYPOGRAPHY_SCALE[1]).assertEqual(CAPTION);
      expect(TYPOGRAPHY_SCALE[2]).assertEqual(BODY);
      expect(TYPOGRAPHY_SCALE[3]).assertEqual(TITLE_ROW);
      expect(TYPOGRAPHY_SCALE[4]).assertEqual(TITLE_SECTION);
      expect(TYPOGRAPHY_SCALE[5]).assertEqual(TITLE_SHEET);
    });

    // ------------------------------------------------------------------
    // Canonical-size predicate
    // ------------------------------------------------------------------
    it('acceptsEveryCanonicalStep', 0, () => {
      for (let i = 0; i < TYPOGRAPHY_SCALE.length; i++) {
        expect(isCanonicalFontSize(TYPOGRAPHY_SCALE[i])).assertTrue();
      }
    });

    it('rejectsAdHocMicroFonts', 0, () => {
      // These exact sizes were the drift the unification removed.
      expect(isCanonicalFontSize(10)).assertFalse();
      expect(isCanonicalFontSize(10.5)).assertFalse();
      expect(isCanonicalFontSize(11.5)).assertFalse();
      expect(isCanonicalFontSize(12.5)).assertFalse();
      expect(isCanonicalFontSize(17)).assertFalse();
      expect(isCanonicalFontSize(0)).assertFalse();
      expect(isCanonicalFontSize(-1)).assertFalse();
    });

    // ------------------------------------------------------------------
    // Tier index
    // ------------------------------------------------------------------
    it('fontTierIndexMapsSmallestToZero', 0, () => {
      expect(fontTierIndex(BADGE)).assertEqual(0);
      expect(fontTierIndex(CAPTION)).assertEqual(1);
      expect(fontTierIndex(BODY)).assertEqual(2);
      expect(fontTierIndex(TITLE_ROW)).assertEqual(3);
      expect(fontTierIndex(TITLE_SECTION)).assertEqual(4);
      expect(fontTierIndex(TITLE_SHEET)).assertEqual(5);
    });

    it('fontTierIndexIsMonotonic', 0, () => {
      let previous: number = -1;
      for (let i = 0; i < TYPOGRAPHY_SCALE.length; i++) {
        const tier: number = fontTierIndex(TYPOGRAPHY_SCALE[i]);
        expect(tier > previous).assertTrue();
        previous = tier;
      }
    });

    it('fontTierIndexRejectsOffScaleSizes', 0, () => {
      expect(fontTierIndex(10)).assertEqual(-1);
      expect(fontTierIndex(10.5)).assertEqual(-1);
      expect(fontTierIndex(12.5)).assertEqual(-1);
      expect(fontTierIndex(99)).assertEqual(-1);
    });

    // ------------------------------------------------------------------
    // Icon glyph tier
    // ------------------------------------------------------------------
    it('iconGlyphTierIsPositiveInteger', 0, () => {
      expect(FONT_ICON > 0).assertTrue();
      expect(Math.floor(FONT_ICON)).assertEqual(FONT_ICON);
      // A glyph is not body copy, but it must stay within the display range
      // so it can never be an unreadable micro-glyph.
      expect(FONT_ICON >= TITLE_ROW).assertTrue();
      expect(FONT_ICON <= TITLE_SHEET).assertTrue();
    });

    // ------------------------------------------------------------------
    // Every canonical size is an integer (crisp 1vp = 1fp rendering)
    // ------------------------------------------------------------------
    it('everyCanonicalStepIsAWholeNumber', 0, () => {
      for (let i = 0; i < TYPOGRAPHY_SCALE.length; i++) {
        expect(Math.floor(TYPOGRAPHY_SCALE[i])).assertEqual(TYPOGRAPHY_SCALE[i]);
      }
    });
  });
}
