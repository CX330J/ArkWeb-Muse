/**
 * TypographyScale.test.ets — pins the canonical six-tier typography scale that
 * the Control Capsule (EdgeControlPill), the Control Hub sheet and all three
 * hub tabs share.
 *
 * Why this exists: the capsule and the hub used to mix ad-hoc 11/12/13/14/15
 * font sizes on sibling cards, so two elements at the same visual hierarchy
 * level could render at different sizes. `DesignTokens.ets` now exposes ONE
 * strictly ordered scale; this suite guards the invariants so a future edit
 * cannot silently reintroduce an off-scale step.
 *
 * Covered:
 *   - the six canonical values (11/12/13/14/15/16)
 *   - strict ascending order + uniqueness (no two tiers collide)
 *   - the `FONT_LABEL` / `FONT_BADGE` aliases stay in lockstep
 *   - `isCanonicalFontSize` / `fontTierIndex` accept exactly the scale and
 *     reject ad-hoc micro-fonts (10 / 10.5 / 12.5 …)
 *   - the icon glyph tier is a positive integer that is NOT body text
 *   - the preserved legacy values (FONT_CAPTION 11 / FONT_BODY_SM 13 /
 *     FONT_BODY 15) so no pre-existing test or layout assumption breaks
 */
import { describe, it, expect } from '@ohos/hypium';
import {
  FONT_BADGE,
  FONT_BODY,
  FONT_BODY_SM,
  FONT_CAPTION,
  FONT_CONTROL,
  FONT_ICON,
  FONT_LABEL,
  FONT_SECTION,
  FONT_TITLE,
  TYPOGRAPHY_SCALE,
  fontTierIndex,
  isCanonicalFontSize
} from '../main/ets/ui/theme/DesignTokens';

export default function typographyScaleTest() {
  describe('typographyScale', () => {
    // ------------------------------------------------------------------
    // Canonical values
    // ------------------------------------------------------------------
    it('exposesTheSixCanonicalSteps', 0, () => {
      expect(FONT_CAPTION).assertEqual(11);
      expect(FONT_CONTROL).assertEqual(12);
      expect(FONT_BODY_SM).assertEqual(13);
      expect(FONT_SECTION).assertEqual(14);
      expect(FONT_BODY).assertEqual(15);
      expect(FONT_TITLE).assertEqual(16);
    });

    it('preservesTheLegacyTokenValues', 0, () => {
      // Existing layouts/tests pin these three exact values.
      expect(FONT_CAPTION).assertEqual(11);
      expect(FONT_BODY_SM).assertEqual(13);
      expect(FONT_BODY).assertEqual(15);
    });

    it('aliasesStayInLockstep', 0, () => {
      expect(FONT_LABEL).assertEqual(FONT_BODY_SM);
      expect(FONT_BADGE).assertEqual(FONT_CAPTION);
    });

    // ------------------------------------------------------------------
    // Ordering / uniqueness
    // ------------------------------------------------------------------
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
      expect(TYPOGRAPHY_SCALE[0]).assertEqual(FONT_CAPTION);
      expect(TYPOGRAPHY_SCALE[1]).assertEqual(FONT_CONTROL);
      expect(TYPOGRAPHY_SCALE[2]).assertEqual(FONT_BODY_SM);
      expect(TYPOGRAPHY_SCALE[3]).assertEqual(FONT_SECTION);
      expect(TYPOGRAPHY_SCALE[4]).assertEqual(FONT_BODY);
      expect(TYPOGRAPHY_SCALE[5]).assertEqual(FONT_TITLE);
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
      expect(fontTierIndex(FONT_CAPTION)).assertEqual(0);
      expect(fontTierIndex(FONT_CONTROL)).assertEqual(1);
      expect(fontTierIndex(FONT_BODY_SM)).assertEqual(2);
      expect(fontTierIndex(FONT_SECTION)).assertEqual(3);
      expect(fontTierIndex(FONT_BODY)).assertEqual(4);
      expect(fontTierIndex(FONT_TITLE)).assertEqual(5);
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
      expect(FONT_ICON >= FONT_SECTION).assertTrue();
      expect(FONT_ICON <= FONT_TITLE).assertTrue();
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
