"use strict";

/* ==========================================================================
   Orchestration Board — "Garden" Pass 2: Full-Bleed Living Landscape,
   Scaled Multi-Species Flora, Tapered Release Vine & Botanical Sub-Views
   ========================================================================== */

var GARDEN_MAX_PLANTS = 12;

/** Short 1-2 word label for a plant in the garden bed. */
function gardenShortPlantLabel(name, kind) {
  var raw = cleanStr(name) || "Session";
  if (kind === "lane") {
    return raw.length > 10 ? raw.slice(0, 9) + "…" : raw;
  }
  var clean = raw.replace(/^.*›\s*/, "").trim();
  var words = clean.split(/\s+/);
  var out = words[0] || clean;
  if (words.length > 1 && (out.length + words[1].length + 1) <= 10) {
    out = out + " " + words[1];
  }
  return out.length > 10 ? out.slice(0, 9) + "…" : out;
}

/** Short 1-word label for a capacity vessel ("Gemini" for Google Gemini). */
function gardenProviderLabel(item) {
  var name = cleanStr(item && item.name) || "Provider";
  if (name.toLowerCase() === "google" && Array.isArray(item.accounts)) {
    for (var a = 0; a < item.accounts.length; a++) {
      var wins = item.accounts[a] && Array.isArray(item.accounts[a].windows) ? item.accounts[a].windows : [];
      for (var w = 0; w < wins.length; w++) {
        if (wins[w] && typeof wins[w].label === "string" && /gemini/i.test(wins[w].label)) {
          return "Gemini";
        }
      }
    }
  }
  return name.split(/\s+/)[0];
}

/** Concise 1-2 word label for below-the-fold release vine step nodes. */
function gardenShortReleaseStepLabel(step) {
  var id = cleanStr(step && step.id) || "";
  var label = cleanStr(step && step.label) || "Step";
  if (/^pr-\d+$/i.test(id)) return "#" + id.slice(3);
  var prMatch = /^#\d+/.exec(label);
  if (prMatch) return prMatch[0];
  if (id === "note") return "Release note";
  if (id === "qualify") return "Qualify";
  if (id === "full-green") return "Full green";
  if (id === "approval") return "Approval";
  if (id === "deploy") return "Deploy";
  var words = label.split(/\s+/).filter(Boolean);
  return words.slice(0, 2).join(" ");
}

/** Concise 1-3 word label for goal plant stage nodes. */
function gardenShortGoalStageLabel(label, isLast, goalTitle) {
  var clean = cleanStr(label) || "Stage";
  if (isLast && clean === cleanStr(goalTitle)) return "Bloom";
  clean = clean.replace(/\s*\([^)]*\)\s*/g, " ").trim();
  var words = clean.split(/\s+/).filter(Boolean);
  if (words.length <= 3 && clean.length <= 20) return clean;
  var out = words.slice(0, 3).join(" ");
  return out.length > 22 ? words.slice(0, 2).join(" ") : out;
}

/* --------------------------------------------------------------------------
   0. Full-Bleed Atmospheric Landscape Backdrop SVG
   -------------------------------------------------------------------------- */

function buildGardenBackdropSvg() {
  var defs = svgEl("defs", null, [
    svgEl("linearGradient", { id: "g-sky-grad", x1: "0", y1: "0", x2: "0.18", y2: "1" }, [
      svgEl("stop", { offset: "0%", "stop-color": "var(--g-sky-top)" }),
      svgEl("stop", { offset: "52%", "stop-color": "var(--g-sky-mid)" }),
      svgEl("stop", { offset: "86%", "stop-color": "var(--g-sky-low)" }),
      svgEl("stop", { offset: "100%", "stop-color": "var(--ob-bg)" })
    ]),
    svgEl("radialGradient", { id: "g-orb-grad", cx: "50%", cy: "50%", r: "50%" }, [
      svgEl("stop", { offset: "0%", "stop-color": "var(--g-orb-core)", "stop-opacity": "0.72" }),
      svgEl("stop", { offset: "45%", "stop-color": "var(--g-orb-mid)", "stop-opacity": "0.24" }),
      svgEl("stop", { offset: "100%", "stop-color": "var(--g-orb-mid)", "stop-opacity": "0" })
    ]),
    svgEl("linearGradient", { id: "g-hill-1", x1: "0", y1: "0", x2: "0", y2: "1" }, [
      svgEl("stop", { offset: "0%", "stop-color": "var(--g-hill-far)" }),
      svgEl("stop", { offset: "100%", "stop-color": "var(--g-hill-far-b)" })
    ]),
    svgEl("linearGradient", { id: "g-hill-2", x1: "0", y1: "0", x2: "0", y2: "1" }, [
      svgEl("stop", { offset: "0%", "stop-color": "var(--g-hill-mid)" }),
      svgEl("stop", { offset: "100%", "stop-color": "var(--g-hill-mid-b)" })
    ]),
    svgEl("linearGradient", { id: "g-soil-grad", x1: "0", y1: "0", x2: "0", y2: "1" }, [
      svgEl("stop", { offset: "0%", "stop-color": "var(--g-soil-top)" }),
      svgEl("stop", { offset: "78%", "stop-color": "var(--g-soil-bot)" }),
      svgEl("stop", { offset: "100%", "stop-color": "var(--ob-bg)" })
    ]),
    svgEl("linearGradient", { id: "g-hill-fade", x1: "0", y1: "0", x2: "0", y2: "1" }, [
      svgEl("stop", { offset: "0%", "stop-color": "var(--ob-bg)", "stop-opacity": "0" }),
      svgEl("stop", { offset: "58%", "stop-color": "var(--ob-bg)", "stop-opacity": "0.82" }),
      svgEl("stop", { offset: "100%", "stop-color": "var(--ob-bg)", "stop-opacity": "1" })
    ]),
    svgEl("pattern", { id: "g-paper-grain", width: "44", height: "44", patternUnits: "userSpaceOnUse" }, [
      svgEl("circle", { cx: "7", cy: "11", r: "0.9", fill: "var(--g-grain-dot)" }),
      svgEl("circle", { cx: "28", cy: "6", r: "0.7", fill: "var(--g-grain-dot)" }),
      svgEl("circle", { cx: "19", cy: "25", r: "1.0", fill: "var(--g-grain-dot)" }),
      svgEl("circle", { cx: "39", cy: "31", r: "0.8", fill: "var(--g-grain-dot)" }),
      svgEl("circle", { cx: "11", cy: "39", r: "0.65", fill: "var(--g-grain-dot)" })
    ])
  ]);

  var clouds = svgEl("g", { class: "garden-bg__clouds" }, [
    svgEl("path", {
      class: "garden-cloud garden-cloud--a",
      d: "M 180 116 C 180 96, 206 86, 232 91 C 246 68, 290 66, 310 86 C 334 82, 354 98, 352 116 C 350 130, 180 130, 180 116 Z"
    }),
    svgEl("path", {
      class: "garden-cloud garden-cloud--b",
      d: "M 770 102 C 770 86, 792 78, 814 82 C 830 62, 870 62, 888 80 C 910 78, 932 90, 930 104 C 928 116, 770 116, 770 102 Z"
    }),
    svgEl("path", {
      class: "garden-cloud garden-cloud--c",
      d: "M 1130 154 C 1130 140, 1148 132, 1168 136 C 1180 121, 1212 122, 1226 136 C 1244 134, 1260 144, 1258 156 C 1256 166, 1130 166, 1130 154 Z"
    })
  ]);

  var motes = svgEl("g", { class: "garden-bg__motes" }, [
    svgEl("circle", { class: "garden-mote garden-mote--1", cx: "126", cy: "174", r: "3.4" }),
    svgEl("circle", { class: "garden-mote garden-mote--2", cx: "368", cy: "212", r: "2.6" }),
    svgEl("circle", { class: "garden-mote garden-mote--3", cx: "620", cy: "130", r: "3.0" }),
    svgEl("circle", { class: "garden-mote garden-mote--4", cx: "958", cy: "168", r: "3.4" }),
    svgEl("circle", { class: "garden-mote garden-mote--5", cx: "1240", cy: "122", r: "2.8" }),
    svgEl("circle", { class: "garden-mote garden-mote--6", cx: "768", cy: "294", r: "2.5" }),
    svgEl("circle", { class: "garden-mote garden-mote--7", cx: "272", cy: "346", r: "2.9" }),
    svgEl("circle", { class: "garden-mote garden-mote--8", cx: "1108", cy: "306", r: "3.1" }),
    svgEl("circle", { class: "garden-mote garden-mote--3", cx: "510", cy: "390", r: "2.6" }),
    svgEl("circle", { class: "garden-mote garden-mote--5", cx: "880", cy: "388", r: "2.7" })
  ]);

  var hills = svgEl("g", { class: "garden-bg__hills" }, [
    // Layer 1: Far misty horizon hill
    svgEl("path", {
      fill: "url(#g-hill-1)",
      d: "M -30 356 C 210 278, 490 326, 760 344 C 1020 362, 1210 272, 1470 324 L 1470 690 L -30 690 Z"
    }),
    // Layer 2: Mid pine-sage hill (anchors flower, vine mound, bloom stalk & back-row plants)
    svgEl("path", {
      fill: "url(#g-hill-2)",
      d: "M -30 410 C 240 374, 520 404, 830 388 C 1080 376, 1260 398, 1470 372 L 1470 690 L -30 690 Z"
    }),
    svgEl("path", {
      class: "garden-bg__ridge-mid",
      fill: "none",
      d: "M -20 410 C 240 374, 520 404, 830 388 C 1080 376, 1260 398, 1460 372"
    }),
    // Layer 3: Near warm soil meadow (anchors front-row plants & vessel shelf stones/stumps)
    svgEl("path", {
      fill: "url(#g-soil-grad)",
      d: "M -30 486 C 260 458, 560 482, 880 468 C 1120 458, 1300 448, 1470 468 L 1470 690 L -30 690 Z"
    }),
    svgEl("path", {
      class: "garden-bg__ridge",
      fill: "none",
      d: "M -20 486 C 260 458, 560 482, 880 468 C 1120 458, 1300 448, 1460 468"
    }),
    // Delicate grass tufts along mid & near meadow crests
    svgEl("g", { class: "garden-bg__tufts", fill: "none" }, [
      svgEl("path", { d: "M 134 468 Q 128 452, 122 444 M 138 468 Q 142 450, 149 446" }),
      svgEl("path", { d: "M 564 472 Q 559 458, 553 452 M 568 472 Q 573 456, 581 452" }),
      svgEl("path", { d: "M 918 464 Q 914 450, 908 444 M 922 464 Q 928 449, 935 446" }),
      svgEl("path", { d: "M 1290 456 Q 1286 442, 1279 436 M 1294 456 Q 1299 441, 1307 438" })
    ]),
    // Soft foreground foliage & grass overlapping the lower edge of the hero
    svgEl("g", { class: "garden-bg__fg-foliage" }, [
      svgEl("path", { class: "garden-bg__fg-leaf", d: "M 32 678 C 18 646, 26 616, 52 606 C 58 634, 52 660, 32 678 Z" }),
      svgEl("path", { class: "garden-bg__fg-leaf", d: "M 56 678 C 68 648, 96 632, 118 642 C 104 662, 82 674, 56 678 Z" }),
      svgEl("path", { class: "garden-bg__fg-leaf", d: "M 754 680 C 742 654, 752 632, 774 628 C 776 650, 768 668, 754 680 Z" }),
      svgEl("path", { class: "garden-bg__fg-leaf", d: "M 1358 678 C 1344 644, 1364 614, 1392 612 C 1396 640, 1380 664, 1358 678 Z" }),
      svgEl("path", { class: "garden-bg__fg-leaf", d: "M 1392 678 C 1408 648, 1434 634, 1456 644 C 1440 666, 1416 676, 1392 678 Z" }),
      svgEl("path", { class: "garden-bg__fg-blade", d: "M 88 678 Q 82 644, 74 632 M 96 678 Q 102 646, 112 636 M 620 680 Q 614 652, 606 642 M 628 680 Q 635 654, 644 646 M 1264 678 Q 1258 646, 1250 636 M 1272 678 Q 1278 650, 1288 642" })
    ]),
    // Rolling hill-shaped soft transition into the page background below
    svgEl("path", {
      fill: "url(#g-hill-fade)",
      d: "M -30 622 C 250 590, 560 644, 920 614 C 1180 592, 1340 618, 1470 606 L 1470 686 L -30 686 Z"
    }),
    svgEl("path", {
      fill: "var(--ob-bg)",
      d: "M -30 658 C 280 632, 620 676, 980 648 C 1220 630, 1360 652, 1470 644 L 1470 686 L -30 686 Z"
    })
  ]);

  return svgEl(
    "svg",
    {
      class: "garden-bg",
      viewBox: "0 0 1440 680",
      preserveAspectRatio: "xMidYMid slice",
      "aria-hidden": "true"
    },
    [
      defs,
      svgEl("rect", { x: "0", y: "0", width: "1440", height: "680", fill: "url(#g-sky-grad)" }),
      svgEl("circle", { cx: "1120", cy: "144", r: "235", fill: "url(#g-orb-grad)", class: "garden-bg__orb" }),
      clouds,
      hills,
      motes,
      svgEl("rect", { x: "0", y: "0", width: "1440", height: "680", fill: "url(#g-paper-grain)", opacity: "0.7" })
    ]
  );
}

/* --------------------------------------------------------------------------
   1. Needs-You Flower (Large Layered Blossom, 200-240px Tall)
   -------------------------------------------------------------------------- */

function buildNeedsFlower() {
  var needs = getNeedsCards();
  var heldCount = getHeld().length;
  var count = needs.cards.length;
  var isLit = needs.reported && count > 0;
  var isClear = needs.reported && count === 0;

  var jump = function () { scrollToTarget(document.getElementById("needs-section")); };
  var jumpToNeed = function (idx) {
    return function () {
      var row = document.getElementById("need-row-" + idx);
      if (row) scrollToTarget(row);
      else jump();
    };
  };

  var cx = 148;
  var cy = 122;
  var svgKids = [
    svgEl("defs", null, [
      svgEl("radialGradient", { id: "g-flower-halo", cx: "50%", cy: "50%", r: "50%" }, [
        svgEl("stop", { offset: "0%", "stop-color": "var(--g-orchid-glow)", "stop-opacity": "0.62" }),
        svgEl("stop", { offset: "55%", "stop-color": "var(--g-orchid-glow)", "stop-opacity": "0.2" }),
        svgEl("stop", { offset: "100%", "stop-color": "var(--g-orchid-glow)", "stop-opacity": "0" })
      ]),
      svgEl("radialGradient", { id: "g-clear-halo", cx: "50%", cy: "50%", r: "50%" }, [
        svgEl("stop", { offset: "0%", "stop-color": "var(--ob-st-done-solid)", "stop-opacity": "0.42" }),
        svgEl("stop", { offset: "62%", "stop-color": "var(--ob-st-done-solid)", "stop-opacity": "0.1" }),
        svgEl("stop", { offset: "100%", "stop-color": "var(--ob-st-done-solid)", "stop-opacity": "0" })
      ]),
      svgEl("linearGradient", { id: "g-petal-back", x1: "0", y1: "0", x2: "0", y2: "1" }, [
        svgEl("stop", { offset: "0%", "stop-color": "var(--g-petal-mid)" }),
        svgEl("stop", { offset: "100%", "stop-color": "var(--g-petal-base)" })
      ]),
      svgEl("linearGradient", { id: "g-petal-front", x1: "0", y1: "0", x2: "0", y2: "1" }, [
        svgEl("stop", { offset: "0%", "stop-color": "var(--g-petal-tip)" }),
        svgEl("stop", { offset: "58%", "stop-color": "var(--g-petal-mid)" }),
        svgEl("stop", { offset: "100%", "stop-color": "var(--g-petal-base)" })
      ]),
      svgEl("linearGradient", { id: "g-bud-grad", x1: "0", y1: "0", x2: "0.3", y2: "1" }, [
        svgEl("stop", { offset: "0%", "stop-color": "var(--g-bud-tip)" }),
        svgEl("stop", { offset: "100%", "stop-color": "var(--g-bud-base)" })
      ])
    ]),
    // Grounded soil mound, contact shadow & two companion sprouts so the flower stands in earth
    svgEl("ellipse", { class: "garden-flower__ground-shadow", cx: "148", cy: "272", rx: "76", ry: "10", "aria-hidden": "true" }),
    svgEl("path", { class: "garden-flower__turf", d: "M 86 273 C 110 256, 186 256, 210 273 Z", "aria-hidden": "true" }),
    svgEl("g", { class: "garden-flower__companions", "aria-hidden": "true" }, [
      // Left companion sprout
      svgEl("path", { class: "garden-companion__stem", d: "M 92 270 Q 86 250, 82 238" }),
      svgEl("path", { class: "garden-companion__leaf", d: "M 86 254 C 72 252, 66 240, 74 232 C 83 234, 88 244, 86 254 Z" }),
      svgEl("path", { class: "garden-companion__leaf garden-companion__leaf--hi", d: "M 84 244 C 94 238, 102 228, 94 222 C 86 226, 82 235, 84 244 Z" }),
      // Right companion sprout
      svgEl("path", { class: "garden-companion__stem", d: "M 204 270 Q 210 252, 216 242" }),
      svgEl("path", { class: "garden-companion__leaf", d: "M 209 256 C 222 254, 228 244, 222 236 C 213 238, 208 247, 209 256 Z" }),
      svgEl("path", { class: "garden-companion__leaf garden-companion__leaf--hi", d: "M 212 248 C 202 242, 196 232, 204 226 C 212 230, 215 239, 212 248 Z" })
    ])
  ];

  var stemAndHead = [];

  // Lush swaying curved stem & broad veined leaves
  stemAndHead.push(
    svgEl("g", { class: "garden-flower__stem-grp", "aria-hidden": "true" }, [
      svgEl("path", {
        class: "garden-flower__stem",
        d: "M 148 268 C 142 232, 139 194, 148 156"
      }),
      svgEl("path", {
        class: "garden-flower__leaf",
        d: "M 145 234 C 102 238, 72 212, 82 184 C 110 180, 140 202, 145 234 Z"
      }),
      svgEl("path", {
        class: "garden-flower__leaf-vein",
        d: "M 141 229 C 122 216, 105 205, 90 192"
      }),
      svgEl("path", {
        class: "garden-flower__leaf garden-flower__leaf--r",
        d: "M 147 216 C 186 216, 214 192, 206 164 C 180 162, 152 184, 147 216 Z"
      }),
      svgEl("path", {
        class: "garden-flower__leaf-vein",
        d: "M 151 211 C 170 200, 185 188, 198 174"
      })
    ])
  );

  var ariaSummary;

  if (isLit) {
    ariaSummary = "Needs you: " + count + (count === 1 ? " decision waiting" : " decisions waiting") + (heldCount > 0 ? ", " + heldCount + " on hold" : "");

    // Luminous orchid aura halo
    stemAndHead.push(svgEl("circle", {
      class: "garden-flower__halo",
      cx: String(cx),
      cy: String(cy),
      r: "118",
      fill: "url(#g-flower-halo)",
      "aria-hidden": "true"
    }));

    // Floating golden pollen motes around the open blossom
    stemAndHead.push(svgEl("g", { class: "garden-flower__pollen", "aria-hidden": "true" }, [
      svgEl("circle", { class: "garden-pollen-dot garden-pollen-dot--1", cx: "54", cy: "82", r: "3.2" }),
      svgEl("circle", { class: "garden-pollen-dot garden-pollen-dot--2", cx: "242", cy: "76", r: "2.8" }),
      svgEl("circle", { class: "garden-pollen-dot garden-pollen-dot--3", cx: "252", cy: "148", r: "3.4" }),
      svgEl("circle", { class: "garden-pollen-dot garden-pollen-dot--4", cx: "44", cy: "156", r: "2.5" }),
      svgEl("circle", { class: "garden-pollen-dot garden-pollen-dot--5", cx: "148", cy: "14", r: "3.0" })
    ]));

    // Back layer: 8 darker rich plum-violet petals for lush botanical fullness
    var backPetals = [];
    for (var bp = 0; bp < 8; bp++) {
      var bDeg = bp * 45 + 22.5;
      backPetals.push(
        svgEl("path", {
          class: "garden-flower__back-petal",
          fill: "url(#g-petal-back)",
          d: "M 0 -18 C -28 -40, -26 -76, 0 -92 C 26 -76, 28 -40, 0 -18 Z",
          transform: "translate(" + cx + "," + cy + ") rotate(" + bDeg + ")"
        })
      );
    }
    stemAndHead.push(svgEl("g", { "aria-hidden": "true" }, backPetals));

    // Front layer: one bright interactive glowing orchid petal per need (cap 12)
    var petalCount = Math.min(12, count);
    var angles = [];
    if (petalCount === 1) angles = [0];
    else if (petalCount === 2) angles = [-42, 42];
    else if (petalCount === 3) angles = [-58, 0, 58];
    else if (petalCount === 4) angles = [-70, -24, 24, 70];
    else {
      for (var pIdx = 0; pIdx < petalCount; pIdx++) {
        angles.push((pIdx * 360) / petalCount);
      }
    }

    var petalWidth = petalCount <= 3 ? 38 : petalCount <= 5 ? 32 : petalCount <= 8 ? 25 : 19;
    var petalReach = petalCount <= 3 ? 108 : petalCount <= 7 ? 102 : 96;

    for (var i = 0; i < petalCount; i++) {
      (function (idx) {
        var card = needs.cards[idx];
        var h = gardenHash(card.id || card.question || ("need-" + idx));
        var jitterA = ((h % 7) - 3) * 1.1;
        var reach = petalReach + ((h >> 4) % 7) - 3;
        var w = petalWidth + ((h >> 8) % 3) - 1;
        var deg = angles[idx] + jitterA;

        var dPetal =
          "M 0 -24 C " + (-w) + " " + (-Math.round(reach * 0.44)) + ", " +
          (-Math.round(w * 0.94)) + " " + (-Math.round(reach * 0.88)) + ", 0 " + (-reach) +
          " C " + Math.round(w * 0.94) + " " + (-Math.round(reach * 0.88)) + ", " +
          w + " " + (-Math.round(reach * 0.44)) + ", 0 -24 Z";

        var petalGrp = svgEl(
          "g",
          {
            class: "garden-petal",
            role: "button",
            "data-seg": "true",
            "data-focus-key": "garden-petal-" + idx,
            "aria-label": "Need " + (idx + 1) + " of " + count + ": " + card.question + ". Jump to this item",
            transform: "translate(" + cx + "," + cy + ") rotate(" + deg.toFixed(1) + ")"
          },
          [
            svgEl("path", { class: "garden-petal__shape", d: dPetal, fill: "url(#g-petal-front)" }),
            svgEl("path", {
              class: "garden-petal__vein",
              d: "M 0 -36 Q " + ((h % 2 === 0 ? 3 : -3)) + " " + (-Math.round(reach * 0.62)) + ", 0 " + (-Math.round(reach * 0.85))
            })
          ]
        );
        attachTip(petalGrp, function () { return needTipSpec(card, idx, count); }, jumpToNeed(idx));
        stemAndHead.push(petalGrp);
      })(i);
    }

    if (count > 12) {
      var moreOrb = svgEl(
        "g",
        {
          class: "garden-flower__more",
          role: "button",
          "data-seg": "true",
          "data-focus-key": "garden-petal-more",
          "aria-label": "Plus " + (count - 12) + " more decisions waiting. Open Needs you",
          transform: "translate(248, 56)"
        },
        [
          svgEl("circle", { r: "22", class: "garden-flower__more-bg" }),
          svgEl("text", { x: "0", y: "5", "text-anchor": "middle", class: "garden-flower__more-txt" }, ["+" + (count - 12)])
        ]
      );
      attachTip(moreOrb, function () {
        return {
          title: (count - 12) + " more decisions",
          status: { word: "Needs you", status: "waiting-you", icon: "ob-ic-waiting-you" },
          list: needs.cards.slice(12, 18).map(function (c) { return c.question; }),
          hint: tapWord() + " to open Needs you"
        };
      }, jump);
      stemAndHead.push(moreOrb);
    }

    // Golden stamen ring + rich Midnight Violet heart with big Fraunces numeral
    var stamens = [];
    for (var st = 0; st < 12; st++) {
      var sRad = (st * Math.PI * 2) / 12;
      stamens.push(svgEl("circle", {
        class: "garden-flower__stamen",
        cx: (cx + Math.cos(sRad) * 45).toFixed(1),
        cy: (cy + Math.sin(sRad) * 45).toFixed(1),
        r: "2.8"
      }));
    }

    var core = svgEl(
      "g",
      {
        class: "garden-flower__core garden-flower__core--lit",
        role: "button",
        "data-seg": "true",
        "data-focus-key": "garden-flower-core",
        "aria-label": ariaSummary + ". Scroll to Needs you"
      },
      [
        svgEl("g", { "aria-hidden": "true" }, stamens),
        svgEl("circle", { class: "garden-flower__disc", cx: String(cx), cy: String(cy), r: "40" }),
        svgEl("text", {
          class: "garden-flower__num",
          x: String(cx),
          y: String(cy + 17),
          "text-anchor": "middle"
        }, [String(count)])
      ]
    );
    attachTip(core, function () {
      var names = needs.cards.slice(0, 6).map(function (c) { return c.question; });
      if (needs.cards.length > 6) names.push("+" + (needs.cards.length - 6) + " more");
      return {
        title: count + (count === 1 ? " decision waits on you" : " decisions wait on you"),
        status: { word: "Needs you", status: "waiting-you", icon: "ob-ic-waiting-you" },
        list: names,
        hint: tapWord() + " to scroll to Needs you"
      };
    }, jump);
    stemAndHead.push(core);
  } else if (isClear) {
    ariaSummary = "Needs you: 0, all clear" + (heldCount > 0 ? ", " + heldCount + " on hold" : "");
    // Soft green calm glow behind closed bud
    stemAndHead.push(svgEl("circle", {
      class: "garden-flower__halo",
      cx: String(cx),
      cy: String(cy),
      r: "98",
      fill: "url(#g-clear-halo)",
      "aria-hidden": "true"
    }));
    var calmBud = svgEl(
      "g",
      {
        class: "garden-flower__core garden-flower__core--clear",
        role: "button",
        "data-seg": "true",
        "data-focus-key": "garden-flower-core",
        "aria-label": ariaSummary + ". Scroll to Needs you"
      },
      [
        svgEl("path", {
          class: "garden-bud__body",
          fill: "url(#g-bud-grad)",
          d: "M 148 44 C 184 74, 192 126, 148 168 C 104 126, 112 74, 148 44 Z"
        }),
        svgEl("path", {
          class: "garden-bud__sepal",
          d: "M 148 172 C 110 158, 98 118, 114 86 C 124 114, 134 140, 148 172 Z"
        }),
        svgEl("path", {
          class: "garden-bud__sepal",
          d: "M 148 172 C 186 158, 198 118, 182 86 C 172 114, 162 140, 148 172 Z"
        }),
        svgEl("circle", { class: "garden-bud__badge", cx: String(cx), cy: "114", r: "27" }),
        svgEl("polyline", {
          class: "garden-bud__check",
          points: "136,115 145,124 162,105"
        })
      ]
    );
    attachTip(calmBud, function () {
      return {
        title: "Nothing needs you",
        status: { word: "All clear", status: "done", icon: "ob-ic-done" },
        lines: ["No decision, approval or answer is waiting on you right now."],
        hint: tapWord() + " to open Needs you"
      };
    }, jump);
    stemAndHead.push(calmBud);
  } else {
    ariaSummary = "Needs you: not reported";
    var unknownBud = svgEl(
      "g",
      {
        class: "garden-flower__core garden-flower__core--unknown",
        role: "button",
        "data-seg": "true",
        "data-focus-key": "garden-flower-core",
        "aria-label": ariaSummary
      },
      [
        svgEl("path", {
          class: "garden-bud__unknown",
          d: "M 148 50 C 182 78, 186 128, 148 166 C 110 128, 114 78, 148 50 Z"
        }),
        svgEl("text", {
          class: "garden-flower__num garden-flower__num--muted",
          x: String(cx),
          y: "130",
          "text-anchor": "middle"
        }, ["?"])
      ]
    );
    attachTip(unknownBud, function () {
      return {
        title: "Needs you",
        status: { word: "Not reported", status: "unknown", icon: "ob-ic-unknown" },
        lines: ["The needs-you queue was not reported in this snapshot."],
        hint: tapWord() + " to open Needs you"
      };
    }, jump);
    stemAndHead.push(unknownBud);
  }

  svgKids.push(svgEl("g", { class: "garden-flower__sway" }, stemAndHead));

  var footKids = [
    el("span", {
      className: "garden-flower__tag",
      "data-status": isLit ? "waiting-you" : isClear ? "done" : "unknown"
    }, [
      svgIcon(isLit ? "ob-ic-waiting-you" : isClear ? "ob-ic-done" : "ob-ic-unknown", "ob-icon--sm"),
      el("span", { text: isLit ? "Needs you" : isClear ? "Clear" : "Unknown" })
    ])
  ];

  if (heldCount > 0) {
    var heldBtn = el("button", {
      type: "button",
      className: "garden-held-pebble",
      "data-focus-key": "garden-held-pebble",
      "aria-label": heldCount + " on hold. Open held sessions"
    }, [
      svgIcon("ob-ic-parked", "ob-icon--sm"),
      el("span", { text: heldCount + " held" })
    ]);
    attachTip(heldBtn, function () {
      return {
        title: heldCount + (heldCount === 1 ? " session on hold" : " sessions on hold"),
        status: { word: "On hold", status: "parked", icon: "ob-ic-parked" },
        lines: ["Held sessions stay quiet out of your queue until resumed."],
        hint: tapWord() + " to manage holds"
      };
    }, function () {
      openDrawer("held", null, "garden-held-pebble");
    });
    footKids.push(heldBtn);
  }

  return el("div", {
    id: "inst-needs",
    className: "garden-flower-zone" + (isLit ? " garden-flower-zone--lit" : ""),
    role: "group",
    "aria-label": ariaSummary,
    "data-tip-root": "true"
  }, [
    svgEl("svg", { class: "garden-flower__svg", viewBox: "0 0 296 286" }, svgKids),
    el("div", { className: "garden-flower__foot" }, footKids)
  ]);
}

/* --------------------------------------------------------------------------
   2. Sweeping Hand-Drawn Release Vine & Large Production Bloom
      (Desktop wide horizontal S-curve + Dedicated Mobile diagonal S-curve)
   -------------------------------------------------------------------------- */

function sampleDesktopVine(u) {
  var p0 = { x: 54, y: 214 };
  var p1 = { x: 184, y: 216 };
  var p2 = { x: 266, y: 74 };
  var p3 = { x: 454, y: 112 };
  var p4 = { x: 604, y: 142 };
  var p5 = { x: 686, y: 170 };
  var p6 = { x: 786, y: 120 };
  var c = Math.max(0, Math.min(1, u));
  if (c <= 0.5) {
    var pt1 = cubicPoint(p0, p1, p2, p3, c * 2);
    pt1.angle = cubicTangentAngle(p0, p1, p2, p3, c * 2);
    return pt1;
  }
  var pt2 = cubicPoint(p3, p4, p5, p6, (c - 0.5) * 2);
  pt2.angle = cubicTangentAngle(p3, p4, p5, p6, (c - 0.5) * 2);
  return pt2;
}

function sampleMobileVine(u) {
  // Compact diagonal S-curve (~218px tall at 390px wide) so headline + flower + vine + bloom + waiting line fit in 1st screen
  var p0 = { x: 38, y: 34 };
  var p1 = { x: 182, y: 18 };
  var p2 = { x: 292, y: 54 };
  var p3 = { x: 180, y: 92 };
  var p4 = { x: 76, y: 126 };
  var p5 = { x: 128, y: 174 };
  var p6 = { x: 264, y: 164 };
  var c = Math.max(0, Math.min(1, u));
  if (c <= 0.5) {
    var pt1 = cubicPoint(p0, p1, p2, p3, c * 2);
    pt1.angle = cubicTangentAngle(p0, p1, p2, p3, c * 2);
    return pt1;
  }
  var pt2 = cubicPoint(p3, p4, p5, p6, (c - 0.5) * 2);
  pt2.angle = cubicTangentAngle(p3, p4, p5, p6, (c - 0.5) * 2);
  return pt2;
}

/** Build a tapered filled organic vine ribbon along sampler(0..uEnd) for hand-drawn width variation. */
function buildTaperedVineRibbon(sampler, uEnd, startHalfW, endHalfW) {
  var steps = 42;
  var leftPts = [];
  var rightPts = [];
  for (var i = 0; i <= steps; i++) {
    var frac = i / steps;
    var u = frac * uEnd;
    var pt = sampler(u);
    var rad = ((pt.angle + 90) * Math.PI) / 180;
    var hw = startHalfW + (endHalfW - startHalfW) * frac + Math.sin(frac * Math.PI * 5) * 0.45;
    leftPts.push((pt.x + Math.cos(rad) * hw).toFixed(1) + "," + (pt.y + Math.sin(rad) * hw).toFixed(1));
    rightPts.unshift((pt.x - Math.cos(rad) * hw).toFixed(1) + "," + (pt.y - Math.sin(rad) * hw).toFixed(1));
  }
  return "M " + leftPts.join(" L ") + " L " + rightPts.join(" L ") + " Z";
}

function buildSampledCenterline(sampler, uEnd) {
  var samples = 48;
  var d = "";
  var prev = null;
  var len = 0;
  for (var i = 0; i <= samples; i++) {
    var u = (i / samples) * uEnd;
    var pt = sampler(u);
    d += (i === 0 ? "M " : " L ") + pt.x.toFixed(1) + " " + pt.y.toFixed(1);
    if (prev) {
      var dx = pt.x - prev.x;
      var dy = pt.y - prev.y;
      len += Math.sqrt(dx * dx + dy * dy);
    }
    prev = pt;
  }
  return { d: d, len: len };
}

function buildVineNodeGraphic(status, idx, isCurrent, scale) {
  var s = scale || 1;
  var sc = isCurrent ? s * 1.24 : s;
  var flip = idx % 2 === 0 ? -1 : 1;
  var inner;

  if (status === "done") {
    var leafRot = flip < 0 ? -36 : 32;
    inner = svgEl("g", { class: "garden-vnode__art", transform: "scale(" + sc.toFixed(2) + ") rotate(" + leafRot + ")" }, [
      svgEl("path", { class: "garden-vnode__petiole", d: "M 0 6 L 0 0" }),
      svgEl("path", {
        class: "garden-vleaf garden-vleaf--done",
        d: "M 0 4 C -17 -5, -20 -27, 0 -38 C 20 -27, 17 -5, 0 4 Z"
      }),
      svgEl("path", { class: "garden-vleaf__vein", d: "M 0 -2 L 0 -30" }),
      svgEl("path", { class: "garden-vleaf__vein", d: "M 0 -14 L -8 -21 M 0 -19 L 8 -25" }),
      svgEl("circle", { class: "garden-vleaf__dew", cx: "0", cy: "-12", r: "2.8" })
    ]);
  } else if (status === "active") {
    inner = svgEl("g", { class: "garden-vnode__art garden-vnode__breathe", transform: "scale(" + sc.toFixed(2) + ")" }, [
      svgEl("circle", { class: "garden-vbud__halo", cx: "0", cy: "-2", r: isCurrent ? "25" : "20" }),
      svgEl("path", { class: "garden-vnode__petiole", d: "M 0 18 L 0 11" }),
      svgEl("path", {
        class: "garden-vbud garden-vbud--active",
        d: "M 0 14 C -15 10, -17 -10, 0 -24 C 17 -10, 15 10, 0 14 Z"
      }),
      svgEl("path", { class: "garden-vbud__calyx", d: "M -11 10 C -5 16, 5 16, 11 10 L 6 5 L 0 9 L -6 5 Z" }),
      svgEl("path", { class: "garden-vleaf__vein", d: "M 0 8 L 0 -15" }),
      svgEl("circle", { class: "garden-vbud__tip", cx: "0", cy: "-4", r: "4.4" })
    ]);
  } else if (status === "needs-you") {
    var miniPetals = [];
    for (var m = 0; m < 5; m++) {
      miniPetals.push(
        svgEl("ellipse", {
          class: "garden-vflower__petal",
          cx: "0",
          cy: "-13",
          rx: "7.2",
          ry: "11",
          transform: "rotate(" + (m * 72) + ")"
        })
      );
    }
    inner = svgEl("g", { class: "garden-vnode__art garden-vnode__pulse", transform: "scale(" + sc.toFixed(2) + ")" }, [
      svgEl("circle", { class: "garden-vflower__halo", cx: "0", cy: "0", r: "28" }),
      svgEl("g", null, miniPetals),
      svgEl("circle", { class: "garden-vflower__core", cx: "0", cy: "0", r: "8.5" }),
      svgEl("circle", { class: "garden-vflower__dot", cx: "0", cy: "-2", r: "2.3" }),
      svgEl("path", { class: "garden-vflower__arc", d: "M -4 4 A 4.4 4.4 0 0 1 4 4" })
    ]);
  } else if (status === "blocked") {
    inner = svgEl("g", { class: "garden-vnode__art", transform: "scale(" + sc.toFixed(2) + ")" }, [
      // Curled withered brown/terracotta leaf hanging beneath the notched vine
      svgEl("path", {
        class: "garden-vleaf garden-vleaf--blocked",
        d: "M 0 2 C -18 10, -21 30, -5 40 C 2 33, 5 29, 11 33 C 17 23, 16 10, 0 2 Z"
      }),
      svgEl("path", { class: "garden-vleaf__vein", d: "M -1 9 Q -6 24, -4 34" }),
      svgEl("circle", { class: "garden-vblocked__disc", cx: "0", cy: "0", r: "14.5" }),
      svgEl("line", { class: "garden-vblocked__x", x1: "-5.5", y1: "-5.5", x2: "5.5", y2: "5.5" }),
      svgEl("line", { class: "garden-vblocked__x", x1: "5.5", y1: "-5.5", x2: "-5.5", y2: "5.5" })
    ]);
  } else if (status === "queued") {
    // Unfinished bud: distinct closed teardrop with thin connecting stem & tiny calyx sepal cup
    var budRot = flip < 0 ? -14 : 14;
    inner = svgEl("g", { class: "garden-vnode__art", transform: "scale(" + s.toFixed(2) + ") rotate(" + budRot + ")" }, [
      svgEl("path", { class: "garden-vbud__stem", d: "M 0 2 L 0 -6" }),
      svgEl("path", {
        class: "garden-vbud garden-vbud--queued",
        d: "M 0 -5 C -11 -9, -11 -22, 0 -31 C 11 -22, 11 -9, 0 -5 Z"
      }),
      svgEl("path", { class: "garden-vbud__fold", d: "M -1 -8 C -4 -15, -3 -22, 0 -27" }),
      svgEl("path", {
        class: "garden-vbud__sepal",
        d: "M -8 -6 C -5 -1, 5 -1, 8 -6 L 5 -11 L 0 -7 L -5 -11 Z"
      })
    ]);
  } else {
    inner = svgEl("g", { class: "garden-vnode__art", transform: "scale(" + s.toFixed(2) + ")" }, [
      svgEl("circle", { class: "garden-vbud--unknown", cx: "0", cy: "0", r: "13" }),
      svgEl("circle", { class: "garden-vbud__qdot", cx: "0", cy: "4.5", r: "1.5" }),
      svgEl("path", { class: "garden-vbud__qmark", d: "M -3.2 -3.2 A 3.4 3.4 0 1 1 2 0 C 0.5 0.8, 0 1.6, 0 2.4" })
    ]);
  }

  return inner;
}

/** Large layered production bloom (~120-145px visual presence on desktop!). */
function buildLargeProductionBloom(state, scale) {
  var sc = scale || 1;
  if (state === "open") {
    var backP = [];
    var frontP = [];
    for (var k = 0; k < 8; k++) {
      backP.push(
        svgEl("path", {
          class: "garden-bloom__petal garden-bloom__petal--open-back",
          d: "M 0 -10 C -14 -28, -12 -50, 0 -62 C 12 -50, 14 -28, 0 -10 Z",
          transform: "rotate(" + (k * 45 + 22.5) + ")"
        })
      );
      frontP.push(
        svgEl("path", {
          class: "garden-bloom__petal garden-bloom__petal--open",
          d: "M 0 -12 C -12 -26, -11 -44, 0 -54 C 11 -44, 12 -26, 0 -12 Z",
          transform: "rotate(" + (k * 45) + ")"
        })
      );
    }
    return svgEl("g", { class: "garden-bloom__art", transform: "scale(" + sc.toFixed(2) + ")" }, [
      svgEl("circle", { class: "garden-bloom__halo garden-bloom__halo--open", cx: "0", cy: "0", r: "64" }),
      svgEl("g", null, backP),
      svgEl("g", null, frontP),
      svgEl("circle", { class: "garden-bloom__heart", cx: "0", cy: "0", r: "18" }),
      svgEl("polyline", { class: "garden-bloom__check", points: "-7,1 -2,6 8,-5" })
    ]);
  }
  if (state === "ready") {
    var readyBack = [-56, -20, 20, 56].map(function (ang) {
      return svgEl("path", {
        class: "garden-bloom__petal garden-bloom__petal--ready-back",
        d: "M 0 12 C -15 -14, -14 -42, 0 -58 C 14 -42, 15 -14, 0 12 Z",
        transform: "rotate(" + ang + ")"
      });
    });
    var readyFront = [-32, 0, 32].map(function (ang) {
      return svgEl("path", {
        class: "garden-bloom__petal garden-bloom__petal--ready",
        d: "M 0 12 C -14 -12, -13 -38, 0 -52 C 13 -38, 14 -12, 0 12 Z",
        transform: "rotate(" + ang + ")"
      });
    });
    return svgEl("g", { class: "garden-bloom__art garden-vnode__breathe", transform: "scale(" + sc.toFixed(2) + ")" }, [
      svgEl("circle", { class: "garden-bloom__halo garden-bloom__halo--ready", cx: "0", cy: "-4", r: "62" }),
      svgEl("g", null, readyBack),
      svgEl("g", null, readyFront),
      svgEl("path", {
        class: "garden-bloom__calyx",
        d: "M -26 24 C -14 4, 14 4, 26 24 C 12 34, -12 34, -26 24 Z"
      })
    ]);
  }
  // Closed layered bud with peeking inner petals and curling outer sepals
  return svgEl("g", { class: "garden-bloom__art", transform: "scale(" + sc.toFixed(2) + ")" }, [
    svgEl("circle", { class: "garden-bloom__halo garden-bloom__halo--closed", cx: "0", cy: "-4", r: "52" }),
    // Inner peeking petals
    svgEl("path", {
      class: "garden-bloom__peek",
      d: "M 0 -50 C 16 -30, 18 -4, 0 18 C -18 -4, -16 -30, 0 -50 Z"
    }),
    // Left & right folded outer bud petals
    svgEl("path", {
      class: "garden-bloom__closed",
      d: "M -2 24 C -30 10, -34 -24, -10 -44 C -4 -22, -2 -2, -2 24 Z"
    }),
    svgEl("path", {
      class: "garden-bloom__closed",
      d: "M 2 24 C 30 10, 34 -24, 10 -44 C 4 -22, 2 -2, 2 24 Z"
    }),
    // Curled lower calyx cradle
    svgEl("path", {
      class: "garden-bloom__calyx",
      d: "M -24 20 C -12 36, 12 36, 24 20 C 10 28, -10 28, -24 20 Z"
    }),
    svgEl("path", {
      class: "garden-bloom__sepal-curl",
      d: "M -18 22 C -32 24, -36 12, -30 4 M 18 22 C 32 24, 36 12, 30 4"
    })
  ]);
}

function buildVineSvgInstance(opts) {
  var isMobile = opts.mobile;
  var sampler = isMobile ? sampleMobileVine : sampleDesktopVine;
  var steps = opts.steps;
  var rel = opts.rel;
  var relStatusKey = opts.relStatusKey;
  var shortStatusWord = opts.shortStatusWord;
  var statusPillMeta = opts.statusPillMeta;
  var doneCount = opts.doneCount;
  var allDone = opts.allDone;
  var furthestActiveIdx = opts.furthestActiveIdx;
  var currentId = opts.currentId;
  var shouldAnimate = opts.shouldAnimate;
  var jumpRelease = opts.jumpRelease;

  var svgKids = [];

  if (!isMobile) {
    // Grounded soil mound + split seed pod on the left hill line
    svgKids.push(
      svgEl("g", { class: "garden-vine__ground", "aria-hidden": "true" }, [
        svgEl("ellipse", { class: "garden-vine__mound-shadow", cx: "56", cy: "234", rx: "48", ry: "7.5" }),
        svgEl("path", { class: "garden-vine__mound", d: "M 12 234 C 24 202, 84 200, 102 234 Z" }),
        svgEl("path", { class: "garden-vine__seedpod", d: "M 36 226 C 34 210, 50 202, 62 212 C 56 222, 46 228, 36 226 Z" }),
        svgEl("path", { class: "garden-vine__seedpod-hi", d: "M 54 224 C 60 212, 74 210, 78 224 C 68 228, 60 228, 54 224 Z" }),
        // Grounded stalk, basal leaves & contact shadow supporting the production bloom on the right
        svgEl("ellipse", { class: "garden-vine__mound-shadow", cx: "816", cy: "234", rx: "44", ry: "7.5" }),
        svgEl("path", { class: "garden-vine__mound", d: "M 780 234 C 792 216, 840 216, 852 234 Z" }),
        svgEl("path", { class: "garden-bloom__stalk", d: "M 816 232 C 818 198, 814 166, 816 130" }),
        svgEl("path", { class: "garden-bloom__stalk-leaf", d: "M 815 212 C 786 212, 768 194, 774 178 C 794 176, 812 192, 815 212 Z" }),
        svgEl("path", { class: "garden-bloom__stalk-leaf garden-bloom__stalk-leaf--r", d: "M 817 204 C 844 202, 862 186, 856 170 C 838 168, 820 184, 817 204 Z" })
      ])
    );
  } else {
    svgKids.push(
      svgEl("g", { class: "garden-vine__ground", "aria-hidden": "true" }, [
        svgEl("ellipse", { class: "garden-vine__mound-shadow", cx: "38", cy: "46", rx: "28", ry: "5" }),
        svgEl("path", { class: "garden-vine__mound", d: "M 14 46 C 20 28, 56 26, 62 46 Z" }),
        // Grounded stalk & leaves under the mobile production bloom
        svgEl("ellipse", { class: "garden-vine__mound-shadow", cx: "304", cy: "208", rx: "30", ry: "5.5" }),
        svgEl("path", { class: "garden-bloom__stalk", d: "M 304 206 C 306 190, 304 176, 304 164" }),
        svgEl("path", { class: "garden-bloom__stalk-leaf", d: "M 304 198 C 284 198, 274 188, 280 178 C 292 178, 302 186, 304 198 Z" }),
        svgEl("path", { class: "garden-bloom__stalk-leaf garden-bloom__stalk-leaf--r", d: "M 305 196 C 324 195, 334 185, 329 176 C 318 176, 308 185, 305 196 Z" })
      ])
    );
  }

  // Tapered track ribbon
  if (steps.length === 0) {
    var emptyLine = buildSampledCenterline(sampler, 1.0);
    svgKids.push(svgEl("path", { class: "garden-vine__track garden-vine__track--dashed", d: emptyLine.d }));
  } else {
    svgKids.push(svgEl("path", {
      class: "garden-vine__ribbon-track",
      d: buildTaperedVineRibbon(sampler, 1.0, isMobile ? 4.4 : 5.6, isMobile ? 2.4 : 2.9)
    }));
  }

  // Active traveled tapered vine + animated centerline + tendrils & side leaves ONLY on the traveled/finished part
  if (steps.length > 0 && furthestActiveIdx >= 0) {
    var nLen = steps.length;
    var uReach = allDone
      ? 1.0
      : nLen === 1
        ? 0.52
        : 0.07 + (furthestActiveIdx / (nLen - 1)) * 0.84;

    // Filled organic tapered active vine
    svgKids.push(svgEl("path", {
      class: "garden-vine__ribbon-active" + (relStatusKey === "blocked" ? " garden-vine__ribbon-active--blocked" : ""),
      d: buildTaperedVineRibbon(sampler, uReach, isMobile ? 4.8 : 6.2, isMobile ? 2.8 : 3.4)
    }));

    // Subtle animated centerline draw on first paint / status change
    var centerSub = buildSampledCenterline(sampler, uReach);
    var activeStroke = svgEl("path", {
      class: "garden-vine__active-hi",
      d: centerSub.d
    });
    animateSvgStroke(activeStroke, centerSub.len, shouldAnimate);
    svgKids.push(activeStroke);

    // Numerous curling tendrils ONLY along the grown/finished portion (none on unfinished!)
    var tendrilUs = isMobile ? [0.11, 0.28, 0.48, 0.68, 0.84] : [0.06, 0.17, 0.29, 0.43, 0.57, 0.71, 0.84];
    for (var tu = 0; tu < tendrilUs.length; tu++) {
      if (tendrilUs[tu] < uReach - 0.02) {
        var tPt = sampler(tendrilUs[tu]);
        var dir = tu % 2 === 0 ? -1 : 1;
        var tD = dir < 0
          ? "M 0 0 C -6 -17, 13 -27, 21 -18 C 26 -11, 18 -3, 12 -9"
          : "M 0 0 C 8 17, -9 28, -17 20 C -23 13, -14 5, -9 11";
        svgKids.push(svgEl("path", {
          class: "garden-vine__tendril",
          d: tD,
          transform: "translate(" + tPt.x.toFixed(1) + "," + tPt.y.toFixed(1) + ") scale(" + (isMobile ? "0.68" : "0.95") + ")",
          "aria-hidden": "true"
        }));
      }
    }

    // Lush side leaves ONLY along the grown/finished portion
    var sideUs = isMobile ? [0.16, 0.36, 0.58, 0.76] : [0.11, 0.23, 0.36, 0.50, 0.64, 0.78];
    for (var su = 0; su < sideUs.length; su++) {
      if (sideUs[su] < uReach - 0.02) {
        var sPt = sampler(sideUs[su]);
        var sFlip = su % 2 === 0 ? -1 : 1;
        svgKids.push(svgEl("path", {
          class: "garden-vine__sideleaf",
          d: "M 0 0 C -8 -9, -5 -20, 4 -22 C 10 -13, 8 -3, 0 0 Z",
          transform: "translate(" + sPt.x.toFixed(1) + "," + sPt.y.toFixed(1) + ") rotate(" + (sFlip * 54) + ") scale(" + (isMobile ? "0.7" : "0.94") + ")",
          "aria-hidden": "true"
        }));
      }
    }
  }

  // Step nodes along the curve
  if (steps.length > 0) {
    var n = steps.length;
    for (var s = 0; s < n; s++) {
      (function (stepObj, idx) {
        var status = typeof stepObj.status === "string" ? stepObj.status : "unknown";
        var u = n === 1 ? 0.48 : 0.07 + (idx / (n - 1)) * 0.84;
        var pt = sampler(u);

        if (status === "blocked") {
          svgKids.push(
            svgEl("g", {
              class: "garden-vine__notch",
              transform: "translate(" + pt.x.toFixed(1) + "," + pt.y.toFixed(1) + ") rotate(" + pt.angle.toFixed(1) + ")",
              "aria-hidden": "true"
            }, [
              svgEl("line", { class: "garden-vine__notch-cut", x1: "-16", y1: "0", x2: "16", y2: "0" }),
              svgEl("line", { class: "garden-vine__notch-tick", x1: "-14", y1: "-11", x2: "-7", y2: "11" }),
              svgEl("line", { class: "garden-vine__notch-tick", x1: "7", y1: "-11", x2: "14", y2: "11" })
            ])
          );
        }

        var meta = getFlowStatusMeta(status);
        var stepLabel = cleanStr(stepObj.label) || "Release step";
        var stepId = cleanStr(stepObj.id) || "step-" + idx;
        var ownerWord = cleanStr(stepObj.owner);
        var isCurr = stepId === currentId;
        var fk = (isMobile ? "seg-release-m-" : "seg-release-") + stepId;

        var nodeGrp = svgEl(
          "g",
          {
            class: "garden-vnode garden-vnode--" + status + (isCurr ? " garden-vnode--current" : ""),
            role: "button",
            "data-seg": "true",
            "data-focus-key": fk,
            "aria-label": "Step " + (idx + 1) + " of " + n + ": " + stepLabel + ", " + meta.label + (ownerWord ? ", owner " + ownerWord : "") + ". Open step details",
            transform: "translate(" + pt.x.toFixed(1) + "," + pt.y.toFixed(1) + ")"
          },
          [
            svgEl("circle", { class: "garden-hit", cx: "0", cy: "0", r: isMobile ? "22" : "28" }),
            buildVineNodeGraphic(status, idx, isCurr, isMobile ? 0.92 : 1.16)
          ]
        );
        attachTip(nodeGrp, function () { return releaseStepSpec(stepObj, idx, n, rel); }, function () {
          openDrawer("step", stepId, fk);
        });
        svgKids.push(nodeGrp);
      })(steps[s], s);
    }
  }

  // Large Grounded Production Bloom at tip of vine
  var bloomState = allDone ? "open" : (relStatusKey === "ready" || relStatusKey === "shipping") ? "ready" : "closed";
  var bloomPos = isMobile ? { x: 304, y: 146 } : { x: 816, y: 112 };
  var bloomFk = isMobile ? "garden-release-bloom-m" : "garden-release-bloom";
  var bloomGrp = svgEl(
    "g",
    {
      class: "garden-bloom garden-bloom--" + bloomState,
      role: "button",
      "data-seg": "true",
      "data-focus-key": bloomFk,
      "aria-label": "Production bloom: release " + shortStatusWord + (steps.length > 0 ? ", " + doneCount + " of " + steps.length + " steps done" : "") + ". Jump to Release flow",
      transform: "translate(" + bloomPos.x + "," + bloomPos.y + ")"
    },
    [
      svgEl("circle", { class: "garden-hit", cx: "0", cy: "0", r: isMobile ? "42" : "60" }),
      buildLargeProductionBloom(bloomState, isMobile ? 0.72 : 1.08)
    ]
  );
  attachTip(bloomGrp, function () {
    var rows = [
      ["Progress", steps.length > 0 ? doneCount + " of " + steps.length + " steps done" : "Not reported"],
      ["ETA", (rel && cleanStr(rel.eta)) || "Not reported"]
    ];
    if (rel && isPlainObject(rel.lastShipped) && cleanStr(rel.lastShipped.pin)) {
      rows.push(["Last shipped", cleanStr(rel.lastShipped.pin).slice(0, 8)]);
    }
    return {
      title: "Production release",
      status: { word: shortStatusWord, status: statusPillMeta.status, icon: statusPillMeta.icon },
      rows: rows,
      hint: tapWord() + " to scroll to Release flow"
    };
  }, jumpRelease);
  svgKids.push(bloomGrp);

  return svgEl(
    "svg",
    {
      class: isMobile ? "garden-vine__svg garden-vine__svg--mobile" : "garden-vine__svg garden-vine__svg--desktop",
      viewBox: isMobile ? "0 0 360 218" : "0 0 890 250"
    },
    svgKids
  );
}

function buildReleaseVine() {
  var flow = appState.flow;
  var rel = flow && isPlainObject(flow.release) ? flow.release : null;
  var steps = rel && Array.isArray(rel.steps) ? rel.steps.filter(isPlainObject) : [];
  var relStatusKey = rel && typeof rel.status === "string" ? rel.status : "unknown";
  var relMeta = getReleaseStatusMeta(relStatusKey);

  var doneCount = 0;
  var sigParts = [relStatusKey];
  var furthestActiveIdx = -1;
  for (var i = 0; i < steps.length; i++) {
    var st = typeof steps[i].status === "string" ? steps[i].status : "unknown";
    sigParts.push(st);
    if (st === "done") {
      doneCount++;
      furthestActiveIdx = i;
    } else if (st === "active" || st === "needs-you" || st === "blocked") {
      furthestActiveIdx = Math.max(furthestActiveIdx, i);
    }
  }
  var allDone = steps.length > 0 && doneCount === steps.length;
  var shortStatusWord = allDone
    ? "Done"
    : relStatusKey === "ready"
      ? "Ready"
      : relStatusKey === "blocked"
        ? "Blocked"
        : relStatusKey === "preparing"
          ? "Preparing"
          : relStatusKey === "shipping"
            ? "Shipping"
            : "Unknown";
  var statusPillMeta = allDone ? { status: "done", icon: "ob-ic-done" } : relMeta;

  var now = rel ? (rel.now === undefined ? deriveReleaseNow(steps) : isPlainObject(rel.now) ? rel.now : null) : null;
  var currentId = now ? cleanStr(now.stepId) : null;

  var sig = sigParts.join(",");
  var shouldAnimate = appState.gauges.releaseSig !== sig;
  appState.gauges.releaseSig = sig;

  var jumpRelease = function () { scrollToTarget(document.getElementById("release-section")); };
  var sharedOpts = {
    steps: steps,
    rel: rel,
    relStatusKey: relStatusKey,
    shortStatusWord: shortStatusWord,
    statusPillMeta: statusPillMeta,
    doneCount: doneCount,
    allDone: allDone,
    furthestActiveIdx: furthestActiveIdx,
    currentId: currentId,
    shouldAnimate: shouldAnimate,
    jumpRelease: jumpRelease
  };

  var headReadout = el("div", { className: "garden-vine-head" }, [
    el("div", { className: "garden-vine-head__left" }, [
      steps.length === 0
        ? el("span", { className: "garden-big-num garden-big-num--muted", text: "—" })
        : el("span", { className: "garden-big-num" }, [
            el("span", { text: String(doneCount) }),
            el("span", { className: "garden-big-num__denom", text: "/" + steps.length })
          ]),
      el("span", { className: "garden-vine-pill", "data-status": statusPillMeta.status }, [
        svgIcon(statusPillMeta.icon, "ob-icon--sm"),
        el("span", { text: shortStatusWord })
      ])
    ])
  ]);

  var statusLineKids = [];
  var statusLineStatus = "unknown";
  if (steps.length === 0) {
    statusLineStatus = "unknown";
    statusLineKids.push(svgIcon("ob-ic-unknown", "ob-icon--sm"), el("span", { text: "Release not reported" }));
  } else if (!now) {
    statusLineStatus = "done";
    statusLineKids.push(svgIcon("ob-ic-done", "ob-icon--sm"), el("span", { text: "Ready in production" }));
  } else if (now.waitingOn === "you") {
    statusLineStatus = "waiting-you";
    var act = isPlainObject(now.action) ? now.action : null;
    var url = act ? safeHttpUrl(act.url) : null;
    statusLineKids.push(
      svgIcon("ob-ic-waiting-you", "ob-icon--sm"),
      el("span", { text: now.stepId === "approval" ? "Waiting on your approval" : "Waiting on you" })
    );
    if (url) {
      statusLineKids.push(
        el("a", {
          className: "ob-btn ob-btn--primary ob-btn--sm garden-approve-btn",
          href: url,
          target: "_blank",
          rel: "noopener noreferrer",
          "data-focus-key": "release-now-action"
        }, [
          el("span", { text: (act && cleanStr(act.label)) || "Approve on GitHub" }),
          svgIcon("ob-ic-link", "ob-icon--sm")
        ])
      );
    }
  } else if (now.waitingOn === "stuck") {
    statusLineStatus = "blocked";
    var whoStuck = cleanStr(now.who);
    statusLineKids.push(svgIcon("ob-ic-blocked", "ob-icon--sm"), el("span", { text: whoStuck ? "Waiting on " + whoStuck : "Blocked on release step" }));
  } else {
    statusLineStatus = "waiting-session";
    var whoLane = cleanStr(now.who);
    statusLineKids.push(svgIcon("ob-ic-waiting-session", "ob-icon--sm"), el("span", { text: whoLane ? "Waiting on " + whoLane : "Waiting on owner" }));
  }

  var statusLine = el("div", { className: "garden-vine-status", "data-status": statusLineStatus }, statusLineKids);
  var vineAria = steps.length === 0
    ? "Release vine: not reported"
    : "Release vine: " + doneCount + " of " + steps.length + " steps done, " + shortStatusWord;

  return el("div", {
    id: "inst-release",
    className: "garden-vine-zone",
    role: "group",
    "aria-label": vineAria,
    "data-tip-root": "true"
  }, [
    headReadout,
    buildVineSvgInstance(Object.assign({ mobile: false }, sharedOpts)),
    buildVineSvgInstance(Object.assign({ mobile: true }, sharedOpts)),
    statusLine
  ]);
}

/* --------------------------------------------------------------------------
   3. Scaled Multi-Species Layered Plant Bed (90-130px tall, Depth & Overlap)
   -------------------------------------------------------------------------- */

function collectGardenPlants() {
  var flow = appState.flow;
  var hasFlowLanes = Boolean(flow && Array.isArray(flow.lanes));
  var managed = hasFlowLanes ? getFlowLanes() : [];
  var other = getOtherSessions();
  if (!hasFlowLanes && other.length === 0 && getRawLanes().length === 0) {
    return { reported: false, plants: [] };
  }

  var askIdx = getAskIndex();
  var plants = [];

  for (var i = 0; i < managed.length; i++) {
    var l = managed[i];
    var id = cleanStr(l.id) || "lane-" + i;
    var name = cleanStr(l.name) || id.toUpperCase();
    var held = isSessionHeld(extractItemSessionKey(l), l.held);
    var hasAsk = !held && sessionHasAsk(l, askIdx, true);
    var isClaim = isUnconfirmedOperatorClaim(l, held, hasAsk);
    var h = typeof l.health === "string" ? l.health : "unknown";
    var isWorking = h === "working" || l.working === true || (Array.isArray(l.flags) && l.flags.indexOf("working") !== -1);

    var cat;
    if (held) cat = "held";
    else if (hasAsk) cat = "waitingYou";
    else if (h === "waiting" && isClaim) cat = "other";
    else if (h === "waiting") cat = "waitingSession";
    else if (isWorking) cat = "working";
    else cat = "other";

    plants.push({
      kind: "lane",
      id: id,
      sessionKey: extractItemSessionKey(l),
      name: name,
      shortLabel: gardenShortPlantLabel(name, "lane"),
      cat: cat,
      statusMeta: getLaneStatusMeta(l, held, hasAsk, isClaim),
      now: cleanStr(l.now),
      waitingOn: cleanStr(l.waitingOn),
      reason: cleanStr(l.reason),
      quietMs: l.quietMs,
      counts: isPlainObject(l.counts) ? l.counts : null
    });
  }

  for (var j = 0; j < other.length; j++) {
    var s = other[j];
    var sId = s.id || "sess-" + j;
    var sHeld = isSessionHeld(extractItemSessionKey(s), s.held);
    var sAsk = !sHeld && sessionHasAsk(s, askIdx, false);
    var sClaim = isUnconfirmedOperatorClaim(s, sHeld, sAsk);
    var sh = typeof s.health === "string" ? s.health : "unknown";

    var sCat;
    if (sHeld) sCat = "held";
    else if (sAsk) sCat = "waitingYou";
    else if (sh === "waiting" && sClaim) sCat = "other";
    else if (sh === "waiting") sCat = "waitingSession";
    else if (sh === "working" || s.working === true) sCat = "working";
    else sCat = "other";

    plants.push({
      kind: "session",
      id: sId,
      sessionKey: s.sessionKey || extractItemSessionKey(s),
      name: s.name || s.tab || "Session",
      shortLabel: gardenShortPlantLabel(s.tab || s.name, "session"),
      cat: sCat,
      statusMeta: sHeld
        ? { status: "parked", icon: "ob-ic-parked", label: "Held" }
        : sAsk
          ? { status: "waiting-you", icon: "ob-ic-waiting-you", label: "Waiting on you" }
          : sCat === "waitingSession"
            ? { status: "waiting-session", icon: "ob-ic-waiting-session", label: "Waiting on peer" }
            : getHealthMeta(sh),
      now: null,
      waitingOn: cleanStr(s.waitingOn),
      reason: cleanStr(s.reason),
      quietMs: s.quietMs,
      counts: null
    });
  }

  var prio = { waitingYou: 0, working: 1, waitingSession: 2, held: 3, other: 4 };
  plants.sort(function (a, b) {
    var pa = prio[a.cat] !== undefined ? prio[a.cat] : 5;
    var pb = prio[b.cat] !== undefined ? prio[b.cat] : 5;
    if (pa !== pb) return pa - pb;
    if (a.kind !== b.kind) return a.kind === "lane" ? -1 : 1;
    return a.name.localeCompare(b.name);
  });

  return { reported: true, plants: plants };
}

/**
 * Shared botanical species SVG generator used by BOTH the Hero Garden AND the Sessions pebble cards.
 * ViewBox 0 0 92 108 — tall expressive species: reeds, round bushes, tulip buds, ferns,
 * calathea, succulent rosettes, clover, mushrooms & wilted sprouts for quiet ones, closed pods for held.
 */
function buildPlantSvg(item, forcedVariant) {
  var h = gardenHash(item.id + ":" + item.kind);
  var variant = forcedVariant !== undefined ? forcedVariant : (h % 8);
  var tilt = (((h >> 3) % 9) - 4) * 1.1;
  var scale = 0.94 + ((h >> 7) % 10) * 0.015;
  var mirror = (h >> 12) % 2 === 1 ? -1 : 1;
  var cat = item.cat;

  var bodyNodes = [
    // Soft soil contact shadow
    svgEl("ellipse", { class: "garden-plant__shadow", cx: "46", cy: "100", rx: "28", ry: "6.5" })
  ];

  if (cat === "waitingYou") {
    bodyNodes.push(svgEl("circle", { class: "garden-plant__halo", cx: "46", cy: "54", r: "38" }));
  }

  var foliageKids = [];
  if (cat === "held") {
    if (h % 2 === 0) {
      // Closed tulip-pod cradled in folded leaves
      foliageKids.push(
        svgEl("path", { class: "garden-plant__foliage-alt", d: "M 46 98 C 24 90, 18 62, 32 42 C 38 60, 42 78, 46 98 Z" }),
        svgEl("path", { class: "garden-plant__foliage-alt", d: "M 46 98 C 68 90, 74 62, 60 42 C 54 60, 50 78, 46 98 Z" }),
        svgEl("path", { class: "garden-plant__foliage", d: "M 46 34 C 60 46, 62 76, 46 98 C 30 76, 32 46, 46 34 Z" }),
        svgEl("path", { class: "garden-plant__vein", d: "M 46 44 L 46 88" })
      );
    } else {
      // Tucked sleeping cocoon bulb
      foliageKids.push(
        svgEl("path", { class: "garden-plant__foliage-alt", d: "M 46 98 C 24 94, 20 68, 34 48 C 40 62, 43 78, 46 98 Z" }),
        svgEl("path", { class: "garden-plant__foliage", d: "M 46 40 C 66 50, 68 80, 46 98 C 26 80, 28 50, 46 40 Z" }),
        svgEl("path", { class: "garden-plant__vein", d: "M 46 50 Q 50 72, 46 90" })
      );
    }
  } else if (cat === "other") {
    var quietVar = h % 3;
    if (quietVar === 0) {
      // Little woodland mushroom duo (distinct quiet species!)
      foliageKids.push(
        svgEl("path", { class: "garden-plant__stem-solid", d: "M 41 98 L 43 66 L 51 66 L 53 98 Z" }),
        svgEl("path", { class: "garden-plant__foliage", d: "M 22 68 C 24 44, 68 44, 70 68 C 56 72, 36 72, 22 68 Z" }),
        svgEl("circle", { class: "garden-plant__spot", cx: "38", cy: "56", r: "3.2" }),
        svgEl("circle", { class: "garden-plant__spot", cx: "54", cy: "54", r: "2.4" }),
        svgEl("path", { class: "garden-plant__stem-solid", d: "M 25 98 L 26 82 L 31 82 L 32 98 Z" }),
        svgEl("path", { class: "garden-plant__foliage-alt", d: "M 16 83 C 18 71, 38 71, 40 83 Z" })
      );
    } else if (quietVar === 1) {
      // Drooping wilted sprout leaning right
      foliageKids.push(
        svgEl("path", { class: "garden-plant__stem", d: "M 40 98 C 38 72, 44 48, 60 44 C 70 42, 74 52, 70 62" }),
        svgEl("path", { class: "garden-plant__foliage", d: "M 59 45 C 74 47, 80 63, 66 76 C 56 68, 53 55, 59 45 Z" }),
        svgEl("path", { class: "garden-plant__foliage-alt", d: "M 41 72 C 24 72, 14 84, 22 95 C 34 94, 41 84, 41 72 Z" })
      );
    } else {
      // Tiny slumped twin sprout
      foliageKids.push(
        svgEl("path", { class: "garden-plant__foliage-alt", d: "M 46 97 C 28 78, 14 76, 12 91 C 24 98, 36 98, 46 97 Z" }),
        svgEl("path", { class: "garden-plant__foliage", d: "M 46 97 C 62 76, 78 75, 80 90 C 68 98, 56 98, 46 97 Z" }),
        svgEl("path", { class: "garden-plant__stem", d: "M 46 97 C 46 78, 52 64, 62 62" })
      );
    }
  } else if (variant === 0) {
    // Tall swaying reeds with plump seed heads
    foliageKids.push(
      svgEl("path", { class: "garden-plant__foliage-alt", d: "M 42 98 C 32 72, 22 44, 24 16 C 32 34, 38 64, 46 98 Z" }),
      svgEl("path", { class: "garden-plant__foliage-alt", d: "M 50 98 C 60 72, 70 46, 68 20 C 60 38, 54 66, 46 98 Z" }),
      svgEl("path", { class: "garden-plant__stem", d: "M 46 98 Q 44 58, 47 22" }),
      svgEl("ellipse", { class: "garden-plant__foliage", cx: "47", cy: "22", rx: "5.5", ry: "14" }),
      svgEl("path", { class: "garden-plant__stem", d: "M 46 98 Q 34 68, 30 42" }),
      svgEl("ellipse", { class: "garden-plant__foliage-hi", cx: "30", cy: "40", rx: "4.5", ry: "11", transform: "rotate(-12 30 40)" })
    );
  } else if (variant === 1) {
    // Graceful tulip-like bud on curving leafy stem
    foliageKids.push(
      svgEl("path", { class: "garden-plant__foliage-alt", d: "M 46 98 C 24 88, 16 64, 26 44 C 34 60, 42 78, 46 98 Z" }),
      svgEl("path", { class: "garden-plant__foliage-alt", d: "M 46 98 C 68 88, 76 66, 66 46 C 58 62, 50 78, 46 98 Z" }),
      svgEl("path", { class: "garden-plant__stem", d: "M 46 98 Q 45 72, 46 46" }),
      svgEl("path", { class: "garden-plant__foliage", d: "M 46 52 C 28 46, 26 24, 38 14 C 44 22, 46 36, 46 52 Z" }),
      svgEl("path", { class: "garden-plant__foliage", d: "M 46 52 C 64 46, 66 24, 54 14 C 48 22, 46 36, 46 52 Z" }),
      svgEl("path", { class: "garden-plant__foliage-hi", d: "M 46 52 C 36 38, 38 18, 46 10 C 54 18, 56 38, 46 52 Z" })
    );
  } else if (variant === 2) {
    // Lush sweeping fern fronds
    foliageKids.push(
      svgEl("path", { class: "garden-plant__foliage-alt", d: "M 46 98 C 34 78, 16 56, 14 28 C 28 28, 42 50, 48 92 Z" }),
      svgEl("path", { class: "garden-plant__foliage", d: "M 46 98 C 56 76, 76 52, 78 24 C 62 24, 48 48, 44 92 Z" }),
      svgEl("path", { class: "garden-plant__foliage-hi", d: "M 46 96 C 36 70, 38 38, 47 18 C 56 38, 56 70, 46 96 Z" }),
      svgEl("path", { class: "garden-plant__vein", d: "M 46 92 Q 58 58, 68 34 M 46 92 Q 34 62, 23 38" })
    );
  } else if (variant === 3) {
    // Plump rounded garden bush with soft foliage clouds
    foliageKids.push(
      svgEl("circle", { class: "garden-plant__foliage-alt", cx: "28", cy: "76", r: "19" }),
      svgEl("circle", { class: "garden-plant__foliage-alt", cx: "64", cy: "76", r: "19" }),
      svgEl("circle", { class: "garden-plant__foliage", cx: "46", cy: "60", r: "25" }),
      svgEl("circle", { class: "garden-plant__foliage-hi", cx: "38", cy: "52", r: "11" }),
      svgEl("circle", { class: "garden-plant__foliage-hi", cx: "56", cy: "62", r: "8" })
    );
  } else if (variant === 4) {
    // Broad paddle calathea leaves on arching stems
    foliageKids.push(
      svgEl("path", { class: "garden-plant__stem", d: "M 46 98 Q 34 74, 28 54" }),
      svgEl("path", { class: "garden-plant__stem", d: "M 46 98 Q 56 68, 62 44" }),
      svgEl("ellipse", { class: "garden-plant__foliage-alt", cx: "26", cy: "50", rx: "15", ry: "24", transform: "rotate(-22 26 50)" }),
      svgEl("ellipse", { class: "garden-plant__foliage", cx: "62", cy: "40", rx: "16", ry: "26", transform: "rotate(18 62 40)" }),
      svgEl("path", { class: "garden-plant__vein", d: "M 59 58 L 65 24 M 29 66 L 23 34" })
    );
  } else if (variant === 5) {
    // Plump succulent lotus rosette
    foliageKids.push(
      svgEl("path", { class: "garden-plant__foliage-alt", d: "M 46 98 C 16 98, 10 74, 22 58 C 34 62, 42 78, 46 98 Z" }),
      svgEl("path", { class: "garden-plant__foliage-alt", d: "M 46 98 C 76 98, 82 74, 70 58 C 58 62, 50 78, 46 98 Z" }),
      svgEl("path", { class: "garden-plant__foliage", d: "M 46 96 C 22 82, 22 50, 36 38 C 44 52, 46 72, 46 96 Z" }),
      svgEl("path", { class: "garden-plant__foliage", d: "M 46 96 C 70 82, 70 50, 56 38 C 48 52, 46 72, 46 96 Z" }),
      svgEl("ellipse", { class: "garden-plant__foliage-hi", cx: "46", cy: "58", rx: "13", ry: "23" })
    );
  } else if (variant === 6) {
    // Tall three-leaf clover clump
    foliageKids.push(
      svgEl("path", { class: "garden-plant__stem", d: "M 46 98 Q 43 74, 46 48" }),
      svgEl("circle", { class: "garden-plant__foliage-alt", cx: "30", cy: "56", r: "16" }),
      svgEl("circle", { class: "garden-plant__foliage-alt", cx: "62", cy: "56", r: "16" }),
      svgEl("circle", { class: "garden-plant__foliage", cx: "46", cy: "36", r: "18" }),
      svgEl("circle", { class: "garden-plant__foliage-hi", cx: "46", cy: "50", r: "7" })
    );
  } else {
    // Mossy hillock with lush crown leaves
    foliageKids.push(
      svgEl("path", { class: "garden-plant__foliage", d: "M 14 98 C 12 68, 28 50, 47 52 C 66 54, 78 70, 76 98 Z" }),
      svgEl("path", { class: "garden-plant__foliage-hi", d: "M 26 78 C 30 62, 44 56, 58 62 C 50 72, 38 78, 26 78 Z" }),
      svgEl("path", { class: "garden-plant__foliage-alt", d: "M 45 54 C 36 42, 37 26, 46 22 C 55 26, 56 42, 45 54 Z" }),
      svgEl("path", { class: "garden-plant__foliage-alt", d: "M 32 60 C 20 52, 18 38, 26 32 C 34 36, 36 48, 32 60 Z" }),
      svgEl("path", { class: "garden-plant__foliage-alt", d: "M 60 60 C 70 52, 74 38, 66 32 C 58 36, 56 48, 60 60 Z" })
    );
  }

  var transformStr = "translate(46 98) rotate(" + tilt.toFixed(1) + ") scale(" + (mirror * scale).toFixed(2) + " " + scale.toFixed(2) + ") translate(-46 -98)";
  bodyNodes.push(svgEl("g", { class: "garden-plant__body", transform: transformStr }, foliageKids));

  return svgEl("svg", { class: "garden-plant__svg", viewBox: "0 0 92 108", "aria-hidden": "true" }, bodyNodes);
}

function plantTipSpec(item) {
  var rows = [];
  if (item.now) rows.push(["Now", cleanTokens(item.now)]);
  if (item.waitingOn) rows.push(["Waits on", cleanTokens(item.waitingOn)]);
  if (item.quietMs != null && item.cat === "working") rows.push(["Quiet", fmtAge(item.quietMs)]);
  if (item.counts) {
    var stat = [];
    if (item.counts.openPrs > 0) stat.push(item.counts.openPrs + " PR" + (item.counts.openPrs === 1 ? "" : "s"));
    if (item.counts.openIssues > 0) stat.push(item.counts.openIssues + " issue" + (item.counts.openIssues === 1 ? "" : "s"));
    if (item.counts.mergedToday > 0) stat.push(item.counts.mergedToday + " merged");
    if (stat.length > 0) rows.push(["Items", stat.join(" · ")]);
  }
  var lines = [];
  if (item.reason && !item.now) lines.push(cleanTokens(item.reason));
  return {
    title: item.name,
    status: { word: item.statusMeta.label, status: item.statusMeta.status, icon: item.statusMeta.icon },
    rows: rows,
    lines: lines,
    hint: tapWord() + (item.kind === "lane" ? " to open lane details" : " to open session details")
  };
}

function buildSessionPlants() {
  var data = collectGardenPlants();
  var backRow = [];
  var frontRow = [];

  if (!data.reported) {
    frontRow.push(el("span", { className: "garden-bed__empty", text: "Sessions not reported" }));
  } else if (data.plants.length === 0) {
    frontRow.push(el("span", { className: "garden-bed__empty", text: "No active sessions" }));
  } else {
    var shown = data.plants.slice(0, GARDEN_MAX_PLANTS);
    var extra = data.plants.slice(GARDEN_MAX_PLANTS);
    var prevVar = -1;

    // Split into organic back depth row (calmer/held/idle + some peers) and lush front row (waiting-you + working)
    for (var i = 0; i < shown.length; i++) {
      (function (item, idx) {
        var h = gardenHash(item.id + ":" + item.kind);
        var v = h % 8;
        if (v === prevVar) v = (v + 3) % 8;
        prevVar = v;
        var delaySec = -((h % 36) * 0.14).toFixed(2);
        var fk = "garden-plant-" + item.kind + "-" + item.id;
        var isForeground = item.cat === "waitingYou" || item.cat === "working" || (idx < 6 && item.cat === "waitingSession");
        var showRestingLabel = item.cat === "waitingYou" || item.cat === "working";
        // Dramatic botanical height variety: tall reeds/ferns up to ~146px, medium bushes ~112px, little sprouts/mushrooms ~64-78px
        var heightTier = item.cat === "other"
          ? "short"
          : item.cat === "held"
            ? "compact"
            : (v === 0 || v === 2 || v === 1)
              ? "tall"
              : (v === 5 || v === 7)
                ? "compact"
                : "mid";
        var glyphIcon =
          item.cat === "waitingYou"
            ? "ob-ic-waiting-you"
            : item.cat === "working"
              ? "ob-ic-working"
              : item.cat === "waitingSession"
                ? "ob-ic-waiting-session"
                : item.cat === "held"
                  ? "ob-ic-parked"
                  : "ob-ic-stale";

        var plantKids = [
          el("span", { className: "garden-plant__visual garden-plant__visual--" + heightTier }, [
            buildPlantSvg(item, v),
            el("span", { className: "garden-plant__badge", "aria-hidden": "true" }, [
              svgIcon(glyphIcon, "garden-plant__badge-ic")
            ])
          ])
        ];
        if (showRestingLabel) {
          plantKids.push(el("span", { className: "garden-plant__pebble", text: item.shortLabel }));
        }

        var btn = el(
          "button",
          {
            type: "button",
            className: "garden-plant" + (isForeground ? " garden-plant--front" : " garden-plant--back"),
            "data-cat": item.cat,
            "data-status": item.statusMeta.status,
            "data-size": heightTier,
            "data-seg": "true",
            "data-focus-key": fk,
            "aria-label": item.name + ", " + item.statusMeta.label + ". Open details",
            style: { "--plant-delay": delaySec + "s" }
          },
          plantKids
        );

        attachTip(btn, function () { return plantTipSpec(item); }, function () {
          if (item.kind === "lane") openDrawer("lane", item.id, fk);
          else if (item.sessionKey) openDrawer("other-session", item.sessionKey, fk);
          else jumpToSessions();
        });

        if (isForeground) frontRow.push(btn);
        else backRow.push(btn);
      })(shown[i], i);
    }

    if (extra.length > 0) {
      var morePebble = el(
        "button",
        {
          type: "button",
          className: "garden-pebble-more",
          "data-seg": "true",
          "data-focus-key": "garden-plants-more",
          "aria-label": "Plus " + extra.length + " more sessions. Scroll to Sessions"
        },
        [el("span", { className: "garden-pebble-more__num", text: "+" + extra.length })]
      );
      attachTip(morePebble, function () {
        return {
          title: extra.length + (extra.length === 1 ? " more session" : " more sessions"),
          status: { word: "Garden bed", status: "parked", icon: "ob-ic-fold-sessions" },
          list: extra.slice(0, 10).map(function (p) { return p.name + " (" + p.statusMeta.label + ")"; }),
          hint: tapWord() + " to jump to Sessions"
        };
      }, jumpToSessions);
      backRow.push(morePebble);
    }
  }

  // Foreground decorative grass blades & fallen leaves framing the soil bed edge
  var fgGrass = svgEl("svg", { class: "garden-bed__fg-grass", viewBox: "0 0 640 36", preserveAspectRatio: "none", "aria-hidden": "true" }, [
    svgEl("path", { class: "garden-fg-blade", d: "M 22 36 Q 16 14, 10 8 M 28 36 Q 32 16, 39 10 M 146 36 Q 140 18, 134 12 M 152 36 Q 158 20, 165 14 M 332 36 Q 326 16, 319 8 M 340 36 Q 346 18, 354 13 M 526 36 Q 520 14, 514 9 M 534 36 Q 540 19, 548 14" }),
    svgEl("path", { class: "garden-fg-leaf", d: "M 244 33 C 236 24, 246 17, 258 23 C 254 31, 248 34, 244 33 Z" }),
    svgEl("path", { class: "garden-fg-leaf", d: "M 448 32 C 454 22, 466 22, 470 30 C 462 34, 453 34, 448 32 Z" })
  ]);

  var bedAria = !data.reported
    ? "Sessions garden bed: not reported"
    : "Sessions garden bed: " + data.plants.length + (data.plants.length === 1 ? " session" : " sessions");

  var bedChildren = [];
  if (backRow.length > 0) bedChildren.push(el("div", { className: "garden-bed__row garden-bed__row--back" }, backRow));
  if (frontRow.length > 0) bedChildren.push(el("div", { className: "garden-bed__row garden-bed__row--front" }, frontRow));
  bedChildren.push(fgGrass);

  return el("div", {
    id: "inst-sessions",
    className: "garden-bed-zone",
    role: "group",
    "aria-label": bedAria,
    "data-tip-root": "true"
  }, [
    el("div", { className: "garden-bed" }, bedChildren)
  ]);
}

/* --------------------------------------------------------------------------
   4. Larger Hand-Drawn Water Vessels (96-118px) on a Wooden/Stone Shelf
   -------------------------------------------------------------------------- */

function buildVesselSvg(item, idx) {
  var variant = idx % 4;
  var clipId = "g-vclip-" + idx;
  var isUnknown = item.pct === null;

  // Four distinct bespoke hand-drawn silhouettes (viewBox 0 0 112 120)
  var bodyD;
  var extraParts = [];
  var bellyTop = 24;
  var bellyBot = 104;

  if (variant === 0) {
    // Round hand-thrown amphora jar
    bodyD = "M 38 20 C 38 13, 74 13, 74 20 C 74 28, 84 34, 88 50 C 94 72, 86 100, 72 106 L 40 106 C 26 100, 18 72, 24 50 C 28 34, 38 28, 38 20 Z";
    extraParts.push(svgEl("path", { class: "garden-vessel__rim", d: "M 34 19 C 44 23, 68 23, 78 19" }));
    bellyTop = 28;
  } else if (variant === 1) {
    // Tall apothecary glass bottle
    bodyD = "M 45 12 C 49 10, 63 10, 67 12 L 68 30 C 78 36, 82 50, 82 72 C 82 94, 76 106, 56 106 C 36 106, 30 94, 30 72 C 30 50, 34 36, 44 30 Z";
    extraParts.push(svgEl("path", { class: "garden-vessel__rim", d: "M 42 13 C 49 16, 63 16, 70 13" }));
    bellyTop = 32;
  } else if (variant === 2) {
    // Garden watering can with curved spout & handle
    bodyD = "M 34 30 C 44 26, 68 26, 78 30 C 84 46, 86 76, 80 98 C 76 105, 68 106, 56 106 C 44 106, 36 105, 32 98 C 26 76, 28 46, 34 30 Z";
    extraParts.push(
      svgEl("path", { class: "garden-vessel__spout", d: "M 30 78 C 18 68, 13 54, 10 38 C 6 35, 11 28, 17 31 C 19 36, 20 42, 21 48 C 23 58, 28 64, 33 67" }),
      svgEl("path", { class: "garden-vessel__handle", d: "M 80 42 C 98 42, 100 78, 82 84" })
    );
    bellyTop = 32;
  } else {
    // Wide ceramic garden bowl
    bodyD = "M 18 46 C 32 42, 80 42, 94 46 C 96 74, 84 102, 56 106 C 28 102, 16 74, 18 46 Z";
    extraParts.push(svgEl("path", { class: "garden-vessel__rim", d: "M 17 46 C 34 51, 78 51, 95 46" }));
    bellyTop = 48;
  }

  var kids = [
    svgEl("defs", null, [
      svgEl("clipPath", { id: clipId }, [svgEl("path", { d: bodyD })])
    ]),
    // Soft resting shadow on shelf
    svgEl("ellipse", { class: "garden-vessel__shadow", cx: "56", cy: "110", rx: "30", ry: "5" })
  ];

  for (var e = 0; e < extraParts.length; e++) kids.push(extraParts[e]);

  if (isUnknown) {
    kids.push(
      svgEl("path", { class: "garden-vessel__wall garden-vessel__wall--dashed", d: bodyD }),
      svgEl("text", { class: "garden-vessel__q", x: "56", y: "78", "text-anchor": "middle" }, ["?"])
    );
  } else {
    var clamped = Math.max(0, Math.min(100, item.pct));
    var span = bellyBot - bellyTop;
    var waterTop = bellyBot - (clamped / 100) * span;
    var waveD =
      "M -44 " + waterTop.toFixed(1) +
      " Q -22 " + (waterTop - 5.2).toFixed(1) + ", 0 " + waterTop.toFixed(1) +
      " T 44 " + waterTop.toFixed(1) +
      " T 88 " + waterTop.toFixed(1) +
      " T 132 " + waterTop.toFixed(1) +
      " T 176 " + waterTop.toFixed(1) +
      " L 176 116 L -44 116 Z";

    var backWaveD =
      "M -44 " + (waterTop + 2.8).toFixed(1) +
      " Q -22 " + (waterTop + 7.2).toFixed(1) + ", 0 " + (waterTop + 2.8).toFixed(1) +
      " T 44 " + (waterTop + 2.8).toFixed(1) +
      " T 88 " + (waterTop + 2.8).toFixed(1) +
      " T 132 " + (waterTop + 2.8).toFixed(1) +
      " T 176 " + (waterTop + 2.8).toFixed(1) +
      " L 176 116 L -44 116 Z";

    var t25 = (bellyBot - span * 0.25).toFixed(1);
    var t50 = (bellyBot - span * 0.5).toFixed(1);
    var t75 = (bellyBot - span * 0.75).toFixed(1);

    kids.push(
      svgEl("path", { class: "garden-vessel__glass", d: bodyD }),
      svgEl("g", { "clip-path": "url(#" + clipId + ")" }, [
        svgEl("path", { class: "garden-vessel__water-back", d: backWaveD }),
        svgEl("path", { class: "garden-vessel__water", d: waveD })
      ]),
      // Quarter tick marks
      svgEl("g", { class: "garden-vessel__ticks", "aria-hidden": "true" }, [
        svgEl("line", { x1: "36", y1: t25, x2: "43", y2: t25 }),
        svgEl("line", { x1: "35", y1: t50, x2: "45", y2: t50 }),
        svgEl("line", { x1: "37", y1: t75, x2: "43", y2: t75 })
      ]),
      // Visible curved glass reflections
      svgEl("path", { class: "garden-vessel__shine", d: "M 36 44 C 32 58, 32 76, 37 92" }),
      svgEl("path", { class: "garden-vessel__shine-sm", d: "M 76 50 C 78 60, 78 70, 76 78" }),
      svgEl("path", { class: "garden-vessel__wall", d: bodyD })
    );
  }

  return svgEl("svg", { class: "garden-vessel__svg", viewBox: "0 0 112 118", "aria-hidden": "true" }, kids);
}

function buildCapacityVessels() {
  var u = appState.usage;
  var summaries = computeProviderCapacitySummaries();
  var shelfKids = [];
  var ariaSummary = "Capacity";

  if (!summaries || summaries.length === 0) {
    var emptyStatus = u.inflight && !u.data ? "working" : "unknown";
    var emptyWord = !appState.served && !u.data
      ? "Offline"
      : u.inflight && !u.data
        ? "Loading"
        : "Unknown";
    ariaSummary = "Capacity: " + emptyWord;
    var placeholder = el("button", {
      type: "button",
      className: "garden-vessel",
      "data-status": emptyStatus,
      "data-seg": "true",
      "data-focus-key": "garden-vessel-empty",
      "aria-label": ariaSummary + ". Open capacity details"
    }, [
      buildVesselSvg({ pct: null, status: emptyStatus }, 0),
      el("span", { className: "garden-vessel__pct", text: emptyStatus === "working" ? "…" : "—" }),
      el("span", { className: "garden-vessel__name", text: emptyWord })
    ]);
    attachTip(placeholder, function () {
      return {
        title: "Capacity",
        status: { word: emptyWord, status: emptyStatus, icon: emptyStatus === "working" ? "ob-ic-working" : "ob-ic-unknown" },
        lines: [emptyStatus === "working" ? "Fetching provider usage windows." : "Provider capacity is not reported right now."],
        hint: tapWord() + " to open capacity details"
      };
    }, openCapacitySection);
    shelfKids.push(placeholder);
  } else {
    var ariaParts = [];
    for (var i = 0; i < summaries.length; i++) {
      (function (item, idx) {
        var shortLabel = gardenProviderLabel(item);
        var isAlert = item.status === "blocked" || item.status === "stale" || item.pct === null;
        var alertIcon = item.status === "blocked" ? "ob-ic-blocked" : item.status === "stale" ? "ob-ic-stale" : "ob-ic-unknown";
        ariaParts.push(item.name + " " + item.valText);

        var meterAttrs = {
          type: "button",
          className: "garden-vessel",
          role: "meter",
          "data-status": item.status,
          "data-seg": "true",
          "data-focus-key": "garden-vessel-" + idx,
          "aria-label": item.name + (shortLabel !== item.name ? " " + shortLabel : "") + " capacity, " + item.valText + ", " + item.badgeText + ". Open capacity details",
          "aria-valuemin": "0",
          "aria-valuemax": "100",
          "aria-valuetext": item.pct !== null ? item.valText : item.badgeText
        };
        if (item.pct !== null) meterAttrs["aria-valuenow"] = String(item.pct);

        var readoutKids = [];
        if (isAlert) readoutKids.push(svgIcon(alertIcon, "garden-vessel__alert-ic"));
        readoutKids.push(el("span", { text: item.pct !== null ? item.pct + "%" : "—" }));

        var btn = el("button", meterAttrs, [
          buildVesselSvg(item, idx),
          el("span", { className: "garden-vessel__pct" }, readoutKids),
          el("span", { className: "garden-vessel__name", text: shortLabel })
        ]);

        attachTip(btn, function () { return capProviderSpec(item); }, openCapacitySection);
        shelfKids.push(btn);
      })(summaries[i], i);
    }
    ariaSummary = "Capacity: " + ariaParts.join(", ");
  }

  // Grounded wooden garden plank resting solidly on two stones/stumps with soil contact shadows
  var shelfPlank = svgEl("svg", { class: "garden-shelf-log", viewBox: "0 0 380 56", preserveAspectRatio: "none", "aria-hidden": "true" }, [
    // Contact shadows under the two ground stones/stumps
    svgEl("ellipse", { class: "garden-shelf-log__shadow", cx: "66", cy: "50", rx: "34", ry: "5.5" }),
    svgEl("ellipse", { class: "garden-shelf-log__shadow", cx: "314", cy: "50", rx: "34", ry: "5.5" }),
    // Left grounded garden stone/stump
    svgEl("path", { class: "garden-shelf-stump", d: "M 42 50 C 40 36, 46 21, 56 19 L 78 19 C 87 22, 92 36, 89 50 Z" }),
    svgEl("path", { class: "garden-shelf-stump__hi", d: "M 53 24 Q 51 35, 53 45 M 70 25 Q 72 34, 71 44" }),
    // Right grounded garden stone/stump
    svgEl("path", { class: "garden-shelf-stump", d: "M 291 50 C 288 36, 294 22, 303 19 L 325 19 C 335 22, 340 36, 338 50 Z" }),
    svgEl("path", { class: "garden-shelf-stump__hi", d: "M 304 25 Q 302 35, 304 45 M 322 24 Q 324 35, 323 44" }),
    // Soft cast shadow directly beneath the wooden plank
    svgEl("path", { class: "garden-shelf-log__cast", d: "M 20 21 C 118 25, 262 25, 360 21 L 354 27 C 260 30, 120 30, 26 27 Z" }),
    // Hand-drawn wooden garden plank resting across the two stones
    svgEl("path", { class: "garden-shelf-log__body", d: "M 14 7 C 110 2, 270 3, 366 7 C 374 8, 375 19, 366 21 C 268 24, 112 23, 14 21 C 5 19, 6 8, 14 7 Z" }),
    svgEl("path", { class: "garden-shelf-log__grain", d: "M 36 12 Q 115 9, 198 13 M 228 12 Q 292 10, 344 13 M 78 17 Q 160 15, 250 17" })
  ]);

  return el("div", {
    id: "inst-capacity",
    className: "garden-vessels-zone",
    role: "group",
    "aria-label": ariaSummary,
    "data-tip-root": "true"
  }, [
    el("div", { className: "garden-vessels-wrap" }, [
      el("div", { className: "garden-vessels" }, shelfKids),
      shelfPlank
    ])
  ]);
}

/* --------------------------------------------------------------------------
   Hero Garden Mount & Partial Capacity Refresh Hooks
   -------------------------------------------------------------------------- */

function renderInstruments() {
  var host = document.getElementById("instruments");
  if (!host) return;
  hideTip();
  clearNode(host);

  var firstPaint = !appState.gauges.gardenRendered;
  appState.gauges.gardenRendered = true;

  var scene = el("div", {
    className: "garden-scene" + (firstPaint ? " garden-scene--enter" : ""),
    "data-garden": "true"
  }, [
    buildGardenBackdropSvg(),
    el("div", { className: "garden-stage flow-wrap" }, [
      el("div", { className: "garden-stage__top" }, [
        buildNeedsFlower(),
        buildReleaseVine()
      ]),
      el("div", { className: "garden-stage__bottom" }, [
        buildSessionPlants(),
        buildCapacityVessels()
      ])
    ])
  ]);

  host.appendChild(scene);
}

function renderCapacityInstrument() {
  var existing = document.getElementById("inst-capacity");
  if (!existing || !existing.parentNode) {
    renderInstruments();
    return;
  }
  var active = document.activeElement;
  var focusKey = active && existing.contains(active) && active.getAttribute ? active.getAttribute("data-focus-key") : null;
  if (existing.contains(tipState.target)) hideTip();
  var nextShelf = buildCapacityVessels();
  existing.parentNode.replaceChild(nextShelf, existing);
  if (focusKey) {
    var again = findByFocusKey(focusKey);
    if (again && typeof again.focus === "function") again.focus({ preventScroll: true });
  }
}

/* --------------------------------------------------------------------------
   Below-the-Fold Botanical Views:
   A) Curved Release Flow Vine   B) Growing Goal Plant Track   C) Corner Blobs
   -------------------------------------------------------------------------- */

/** Wavy botanical SVG vine for the detailed Next Release section (bigger nodes, 1-2 word labels, tooltips + drawer). */
function buildReleaseFlowVine(steps, rel) {
  var n = steps.length;
  var firstNotDoneIdx = -1;
  var furthestActiveIdx = -1;
  for (var i = 0; i < n; i++) {
    var st = typeof steps[i].status === "string" ? steps[i].status : "unknown";
    if (firstNotDoneIdx === -1 && st !== "done") firstNotDoneIdx = i;
    if (st === "done" || st === "active" || st === "needs-you" || st === "blocked") furthestActiveIdx = i;
  }
  var allDone = n > 0 && firstNotDoneIdx === -1;

  // Wavy horizontal cubic Bezier across viewBox 0..1080 x 0..146
  function sampleFlow(u) {
    var p0 = { x: 52, y: 78 };
    var p1 = { x: 244, y: 28 };
    var p2 = { x: 384, y: 118 };
    var p3 = { x: 540, y: 68 };
    var p4 = { x: 696, y: 20 };
    var p5 = { x: 838, y: 112 };
    var p6 = { x: 1028, y: 64 };
    var c = Math.max(0, Math.min(1, u));
    if (c <= 0.5) {
      var a = cubicPoint(p0, p1, p2, p3, c * 2);
      a.angle = cubicTangentAngle(p0, p1, p2, p3, c * 2);
      return a;
    }
    var b = cubicPoint(p3, p4, p5, p6, (c - 0.5) * 2);
    b.angle = cubicTangentAngle(p3, p4, p5, p6, (c - 0.5) * 2);
    return b;
  }

  var svgKids = [
    svgEl("path", { class: "garden-vine__ribbon-track", d: buildTaperedVineRibbon(sampleFlow, 1.0, 6.0, 3.4) })
  ];
  if (furthestActiveIdx >= 0) {
    var reachU = allDone ? 1.0 : n === 1 ? 0.5 : (furthestActiveIdx / (n - 1));
    svgKids.push(svgEl("path", {
      class: "garden-vine__ribbon-active" + (rel && rel.status === "blocked" ? " garden-vine__ribbon-active--blocked" : ""),
      d: buildTaperedVineRibbon(sampleFlow, reachU, 6.4, 3.8)
    }));
    // Decorative tendrils & small side leaves ONLY on the traveled portion (matching hero vine)
    var flowTendrils = [0.08, 0.22, 0.36, 0.52, 0.68, 0.84];
    for (var fti = 0; fti < flowTendrils.length; fti++) {
      if (flowTendrils[fti] < reachU - 0.02) {
        var ftPt = sampleFlow(flowTendrils[fti]);
        var ftDir = fti % 2 === 0 ? -1 : 1;
        svgKids.push(svgEl("path", {
          class: "garden-vine__tendril",
          d: ftDir < 0
            ? "M 0 0 C -6 -16, 12 -25, 19 -17 C 24 -10, 17 -3, 11 -8"
            : "M 0 0 C 7 16, -8 25, -16 18 C -21 11, -13 4, -8 10",
          transform: "translate(" + ftPt.x.toFixed(1) + "," + ftPt.y.toFixed(1) + ")",
          "aria-hidden": "true"
        }));
      }
    }
    var flowSideLeaves = [0.15, 0.30, 0.46, 0.62, 0.78];
    for (var fsi = 0; fsi < flowSideLeaves.length; fsi++) {
      if (flowSideLeaves[fsi] < reachU - 0.02) {
        var fsPt = sampleFlow(flowSideLeaves[fsi]);
        var fsFlip = fsi % 2 === 0 ? -1 : 1;
        svgKids.push(svgEl("path", {
          class: "garden-vine__sideleaf",
          d: "M 0 0 C -8 -9, -5 -20, 4 -22 C 10 -13, 8 -3, 0 0 Z",
          transform: "translate(" + fsPt.x.toFixed(1) + "," + fsPt.y.toFixed(1) + ") rotate(" + (fsFlip * 50) + ")",
          "aria-hidden": "true"
        }));
      }
    }
  }

  var desktopLabels = [];
  var mobileItems = [];

  for (var idx = 0; idx < n; idx++) {
    (function (step, sIdx) {
      var rawStatus = typeof step.status === "string" ? step.status : "unknown";
      var meta = getFlowStatusMeta(rawStatus);
      var stepId = cleanStr(step.id) || "step-" + sIdx;
      var fk = "step-" + stepId;
      var shortLbl = gardenShortReleaseStepLabel(step);
      var fullLbl = cleanStr(step.label) || shortLbl;
      var isCurr = sIdx === firstNotDoneIdx;
      var u = n === 1 ? 0.5 : sIdx / (n - 1);
      var pt = sampleFlow(u);

      if (rawStatus === "blocked") {
        svgKids.push(
          svgEl("g", {
            class: "garden-vine__notch",
            transform: "translate(" + pt.x.toFixed(1) + "," + pt.y.toFixed(1) + ") rotate(" + pt.angle.toFixed(1) + ")",
            "aria-hidden": "true"
          }, [
            svgEl("line", { class: "garden-vine__notch-cut", x1: "-15", y1: "0", x2: "15", y2: "0" }),
            svgEl("line", { class: "garden-vine__notch-tick", x1: "-13", y1: "-10", x2: "-6", y2: "10" }),
            svgEl("line", { class: "garden-vine__notch-tick", x1: "6", y1: "-10", x2: "13", y2: "10" })
          ])
        );
      }

      var nodeGrp = svgEl(
        "g",
        {
          class: "garden-vnode garden-vnode--" + rawStatus + (isCurr ? " garden-vnode--current" : ""),
          role: "button",
          "data-seg": "true",
          "data-focus-key": fk,
          "aria-label": fullLbl + ", " + meta.label + (cleanStr(step.owner) ? ", owner " + cleanStr(step.owner) : "") + ". Open step details",
          transform: "translate(" + pt.x.toFixed(1) + "," + pt.y.toFixed(1) + ")"
        },
        [
          svgEl("circle", { class: "garden-hit", cx: "0", cy: "0", r: "30" }),
          buildVineNodeGraphic(rawStatus, sIdx, isCurr, 1.22)
        ]
      );
      attachTip(nodeGrp, function () { return releaseStepSpec(step, sIdx, n, rel); }, function () {
        openDrawer("step", stepId, fk);
      });
      svgKids.push(nodeGrp);

      // HTML 1-2 word label aligned directly below each vine node (guaranteed >= 13px!)
      var lblBtn = el("button", {
        type: "button",
        className: "garden-flow-lbl",
        "data-status": meta.status,
        "data-seg": "true",
        style: { left: ((pt.x / 1080) * 100).toFixed(2) + "%" },
        "aria-label": fullLbl + ", " + meta.label,
        onClick: function () { openDrawer("step", stepId, fk); }
      }, [
        el("span", { className: "garden-flow-lbl__text", text: shortLbl }),
        el("span", { className: "garden-flow-lbl__word", text: meta.label })
      ]);
      attachTip(lblBtn, function () { return releaseStepSpec(step, sIdx, n, rel); }, function () {
        openDrawer("step", stepId, fk);
      });
      desktopLabels.push(lblBtn);

      // Mobile vertical botanical vine row
      var mBtn = el("button", {
        type: "button",
        className: "garden-flow-mrow",
        "data-status": meta.status,
        "data-focus-key": "step-m-" + stepId,
        "aria-label": fullLbl + ", " + meta.label,
        onClick: function () { openDrawer("step", stepId, "step-m-" + stepId); }
      }, [
        el("span", { className: "garden-flow-mrow__node", "data-status": meta.status, "aria-hidden": "true" }, [
          gardenStationBotanicalIcon("release", rawStatus, sIdx, n)
        ]),
        el("span", { className: "garden-flow-mrow__main" }, [
          el("span", { className: "garden-flow-mrow__title", text: shortLbl }),
          makePill(meta, true)
        ])
      ]);
      attachTip(mBtn, function () { return releaseStepSpec(step, sIdx, n, rel); }, function () {
        openDrawer("step", stepId, "step-m-" + stepId);
      });
      mobileItems.push(mBtn);
    })(steps[idx], idx);
  }

  return el("div", { className: "garden-release-vine", "data-tip-root": "true", role: "group", "aria-label": "Next release steps" }, [
    el("div", { className: "garden-release-vine__desktop" }, [
      svgEl("svg", { class: "garden-release-vine__svg", viewBox: "0 0 1080 146" }, svgKids),
      el("div", { className: "garden-release-vine__labels" }, desktopLabels)
    ]),
    el("div", { className: "garden-release-vine__mobile" }, mobileItems)
  ]);
}

/** Growing plant stage track for Goals: seed -> sprout -> leafy stem -> bloom along a curved stem. */
function buildGoalPlantTrack(stages, goalId, goalTitle) {
  var n = stages.length;
  var firstNotDone = -1;
  var furthestDoneOrActive = -1;
  for (var i = 0; i < n; i++) {
    var st = typeof stages[i].status === "string" ? stages[i].status : "unknown";
    if (firstNotDone === -1 && st !== "done") firstNotDone = i;
    if (st === "done" || st === "active" || st === "needs-you" || st === "blocked") furthestDoneOrActive = i;
  }
  var allDone = n > 0 && firstNotDone === -1;

  function sampleStem(u) {
    var p0 = { x: 48, y: 42 };
    var p1 = { x: 180, y: 58 };
    var p2 = { x: 340, y: 14 };
    var p3 = { x: 472, y: 34 };
    var pt = cubicPoint(p0, p1, p2, p3, Math.max(0, Math.min(1, u)));
    pt.angle = cubicTangentAngle(p0, p1, p2, p3, Math.max(0, Math.min(1, u)));
    return pt;
  }

  var stemSvgKids = [
    svgEl("path", { class: "garden-goal-stem__track", d: buildSampledCenterline(sampleStem, 1.0).d })
  ];
  if (furthestDoneOrActive >= 0) {
    var reachU = allDone ? 1.0 : n === 1 ? 0.5 : (furthestDoneOrActive / (n - 1));
    stemSvgKids.push(svgEl("path", { class: "garden-goal-stem__grown", d: buildSampledCenterline(sampleStem, reachU).d }));
  }

  var stageBtns = [];
  for (var idx = 0; idx < n; idx++) {
    (function (stage, sIdx) {
      var rawStatus = typeof stage.status === "string" ? stage.status : "unknown";
      var meta = getFlowStatusMeta(rawStatus);
      var isLast = n > 1 && sIdx === n - 1;
      var isFirst = sIdx === 0;
      var isCurr = sIdx === firstNotDone;
      var shortLbl = gardenShortGoalStageLabel(stage.label, isLast, goalTitle);
      var fullLbl = cleanStr(stage.label) || shortLbl;
      var owner = cleanStr(stage.owner);
      var stageKey = goalId + "::" + sIdx;
      var fk = "stage-" + goalId + "-" + sIdx;

      // Progressive botanical growth role: seed -> sprout -> leafy stem -> bloom
      var growthRole = isLast ? "bloom" : isFirst ? "seed" : (sIdx === 1 ? "sprout" : "leaf");
      var u = n === 1 ? 0.5 : sIdx / (n - 1);
      var pt = sampleStem(u);

      var btn = el("button", {
        type: "button",
        className: "garden-gstage" + (isCurr ? " garden-gstage--current" : ""),
        "data-status": meta.status,
        "data-role": growthRole,
        "data-seg": "true",
        "data-focus-key": fk,
        "aria-label": fullLbl + ", " + meta.label + (owner ? ", owner " + owner : "") + ". Open stage details",
        style: { "--stage-y": Math.round((pt.y - 34) * 0.45) + "px" },
        onClick: function () { openDrawer("stage", stageKey, fk); }
      }, [
        el("span", { className: "garden-gstage__node", "data-status": meta.status, "data-current": isCurr ? "true" : null, "aria-hidden": "true" }, [
          gardenGoalStageBotanicalSvg(growthRole, rawStatus)
        ]),
        el("span", { className: "garden-gstage__lbl", text: shortLbl }),
        el("span", { className: "garden-gstage__state", "data-status": meta.status }, [
          svgIcon(meta.icon, "garden-gstage__ic"),
          el("span", { text: meta.label })
        ])
      ]);

      attachTip(btn, function () {
        var rows = [["Owner", owner || "Unassigned"]];
        var sinceMs = parseIsoMs(stage.since);
        if (sinceMs !== null) rows.push(["Since", tipWhen(sinceMs)]);
        return {
          title: fullLbl,
          status: { word: meta.label, status: meta.status, icon: meta.icon },
          rows: rows,
          hint: tapWord() + " to open stage details"
        };
      }, function () { openDrawer("stage", stageKey, fk); });

      stageBtns.push(btn);
    })(stages[idx], idx);
  }

  return el("div", { className: "garden-goal-track", "data-tip-root": "true", role: "group", "aria-label": goalTitle + " stages" }, [
    svgEl("svg", { class: "garden-goal-stem", viewBox: "0 0 520 68", preserveAspectRatio: "none", "aria-hidden": "true" }, stemSvgKids),
    el("div", { className: "garden-goal-stages", style: { "--stage-count": String(n) } }, stageBtns)
  ]);
}

function gardenGoalStageBotanicalSvg(role, rawStatus) {
  if (rawStatus === "needs-you") {
    return svgEl("svg", { class: "garden-node-svg", viewBox: "0 0 28 28", "aria-hidden": "true" }, [
      svgEl("circle", { cx: "14", cy: "7", r: "3.8", class: "gn-petal" }),
      svgEl("circle", { cx: "20.4", cy: "11.6", r: "3.8", class: "gn-petal" }),
      svgEl("circle", { cx: "18", cy: "19", r: "3.8", class: "gn-petal" }),
      svgEl("circle", { cx: "10", cy: "19", r: "3.8", class: "gn-petal" }),
      svgEl("circle", { cx: "7.6", cy: "11.6", r: "3.8", class: "gn-petal" }),
      svgEl("circle", { cx: "14", cy: "13.5", r: "4.2", class: "gn-core" }),
      svgEl("circle", { cx: "14", cy: "12.5", r: "1.3", class: "gn-ink-dot" })
    ]);
  }
  if (rawStatus === "blocked") {
    return svgEl("svg", { class: "garden-node-svg", viewBox: "0 0 28 28", "aria-hidden": "true" }, [
      svgEl("circle", { cx: "14", cy: "14", r: "10.5", class: "gn-ring gn-ring--blocked" }),
      svgEl("line", { x1: "9.5", y1: "9.5", x2: "18.5", y2: "18.5", class: "gn-stroke" }),
      svgEl("line", { x1: "18.5", y1: "9.5", x2: "9.5", y2: "18.5", class: "gn-stroke" })
    ]);
  }
  if (role === "bloom") {
    if (rawStatus === "done") {
      return svgEl("svg", { class: "garden-node-svg", viewBox: "0 0 28 28", "aria-hidden": "true" }, [
        svgEl("circle", { cx: "14", cy: "7", r: "3.6", class: "gn-fill" }),
        svgEl("circle", { cx: "20.5", cy: "11.5", r: "3.6", class: "gn-fill" }),
        svgEl("circle", { cx: "18", cy: "19", r: "3.6", class: "gn-fill" }),
        svgEl("circle", { cx: "10", cy: "19", r: "3.6", class: "gn-fill" }),
        svgEl("circle", { cx: "7.5", cy: "11.5", r: "3.6", class: "gn-fill" }),
        svgEl("circle", { cx: "14", cy: "14", r: "4", class: "gn-center" })
      ]);
    }
    return svgEl("svg", { class: "garden-node-svg", viewBox: "0 0 28 28", "aria-hidden": "true" }, [
      svgEl("path", { d: "M 14 4 C 20 9, 20 18, 14 23 C 8 18, 8 9, 14 4 Z", class: rawStatus === "active" ? "gn-fill" : "gn-outline" }),
      svgEl("path", { d: "M 9 19 C 11.5 23, 16.5 23, 19 19", class: "gn-stroke" })
    ]);
  }
  if (role === "seed") {
    return svgEl("svg", { class: "garden-node-svg", viewBox: "0 0 28 28", "aria-hidden": "true" }, [
      svgEl("path", { d: "M 14 5 C 19 9, 20 16, 18 20 C 17 22.5, 15.5 23.5, 14 23.5 C 12.5 23.5, 11 22.5, 10 20 C 8 16, 9 9, 14 5 Z", class: rawStatus === "done" || rawStatus === "active" ? "gn-fill" : "gn-outline" }),
      rawStatus === "done"
        ? svgEl("polyline", { points: "10.5,14.5 13,17 17.5,11.5", class: "gn-check" })
        : svgEl("line", { x1: "14", y1: "10", x2: "14", y2: "18", class: "gn-stroke" })
    ]);
  }
  if (role === "sprout" || rawStatus === "active") {
    return svgEl("svg", { class: "garden-node-svg", viewBox: "0 0 28 28", "aria-hidden": "true" }, [
      svgEl("path", { d: "M 14 23 V 12", class: "gn-stroke" }),
      svgEl("path", { d: "M 14 15 C 8 15, 6 11, 7.5 6.8 C 11.5 6.2, 14.5 9.5, 14 15 Z", class: rawStatus === "queued" ? "gn-outline" : "gn-fill" }),
      svgEl("path", { d: "M 14 13 C 19.5 13, 21.5 9.5, 20.5 5.5 C 16.5 5, 13.5 8, 14 13 Z", class: rawStatus === "queued" ? "gn-outline" : "gn-fill" })
    ]);
  }
  // Leafy stem (done or queued)
  return svgEl("svg", { class: "garden-node-svg", viewBox: "0 0 28 28", "aria-hidden": "true" }, [
    svgEl("path", { d: "M 21 6 C 12 6, 6 12, 7 21 C 16 22, 22 16, 21 6 Z", class: rawStatus === "done" ? "gn-fill" : "gn-outline" }),
    rawStatus === "done"
      ? svgEl("polyline", { points: "10.5,14.5 13,17 18,11", class: "gn-check" })
      : svgEl("line", { x1: "9", y1: "19", x2: "17", y2: "11", class: "gn-stroke" })
  ]);
}

/** Unique organic decorative botanical leaf-vein / blob in a corner of any garden panel. */
function buildGoalCornerBlob(idx) {
  var corner = idx % 4;
  var d = corner === 0
    ? "M 12 48 C 2 22, 28 2, 54 14 C 74 24, 68 58, 44 66 C 24 72, 18 62, 12 48 Z"
    : corner === 1
      ? "M 16 18 C 36 2, 68 12, 66 40 C 64 62, 34 72, 16 58 C 4 48, 2 30, 16 18 Z"
      : corner === 2
        ? "M 20 8 C 44 4, 72 24, 62 50 C 54 70, 22 68, 10 48 C 0 32, 4 12, 20 8 Z"
        : "M 10 34 C 12 10, 44 2, 60 22 C 74 40, 60 68, 34 66 C 14 64, 8 50, 10 34 Z";
  var vein = corner === 0
    ? "M 22 54 Q 38 36, 56 20 M 34 42 L 28 28 M 44 32 L 56 36"
    : corner === 1
      ? "M 20 52 Q 38 38, 56 20 M 34 42 L 46 48 M 44 32 L 38 20"
      : corner === 2
        ? "M 18 22 Q 36 38, 54 54 M 32 34 L 46 28 M 42 44 L 34 56"
        : "M 54 54 Q 36 38, 20 20 M 40 42 L 28 48 M 30 32 L 38 20";
  return svgEl("svg", { class: "garden-goal-blob garden-goal-blob--c" + corner, viewBox: "0 0 76 76", "aria-hidden": "true" }, [
    svgEl("path", { class: "garden-goal-blob__shape", d: d }),
    svgEl("path", { class: "garden-goal-blob__vein", d: vein })
  ]);
}

/** Hand-drawn wavy botanical top edge inside opened Details fold panels. */
function buildFoldWaveEdge() {
  return svgEl("svg", {
    class: "fold__wave-edge",
    viewBox: "0 0 600 14",
    preserveAspectRatio: "none",
    "aria-hidden": "true"
  }, [
    svgEl("path", {
      class: "fold__wave-path",
      d: "M 0 7 Q 45 1, 90 7 T 180 7 T 270 7 T 360 7 T 450 7 T 540 7 T 600 7"
    })
  ]);
}

function gardenStationBotanicalIcon(kind, rawStatus, idx, total) {
  var isLast = total > 1 && idx === total - 1;
  if (kind === "release") {
    if (isLast) return gardenGoalStageBotanicalSvg("bloom", rawStatus);
    if (rawStatus === "done") return gardenGoalStageBotanicalSvg("leaf", "done");
    if (rawStatus === "active") return gardenGoalStageBotanicalSvg("sprout", "active");
    if (rawStatus === "needs-you") return gardenGoalStageBotanicalSvg("leaf", "needs-you");
    if (rawStatus === "blocked") return gardenGoalStageBotanicalSvg("leaf", "blocked");
    return gardenGoalStageBotanicalSvg("seed", rawStatus);
  }
  return gardenGoalStageBotanicalSvg(isLast && kind === "goal" ? "bloom" : idx === 0 && kind === "goal" ? "seed" : "sprout", rawStatus);
}
