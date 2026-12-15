# Generates the light box v2 printed parts in a running SolidWorks session.
#
#   powershell -ExecutionPolicy Bypass -File lightbox_generate.ps1 [-What gauge|blockA|blockB|bracketA|bracketB|footA|footB|spacer|handleA|handleB|bar|saddle|saddleBase|bail|testSocket|testTenon|testInsert|chanMock|mock|housing|diffuser|chanSide|chanEnd|assembly] [-ImgDir <dir>]
#   powershell -ExecutionPolicy Bypass -File lightbox_generate.ps1 -What stl -StlTag <tag> [-StlParts a,b,...]
#
# The second form writes fine STL print files to ../stl/lb_<part>_<tag>.STL. "name=part" in the list writes
# lb_<name>_<tag>.STL from lb_<part>.SLDPRT: the top bracket is one part, "bracket=bracket_A".
#   powershell -ExecutionPolicy Bypass -File lightbox_generate.ps1 -What views -ImgDir <dir> [-Views "name,view,id,turn,tilt,zoom;..."]
# writes perspective pictures of the assembly (lb_light_box.SLDASM, which -What assembly makes and refreshes).
# Every dimension comes from lightbox_params.json (millimetres). Edit it and run again: parts are
# stripped and rebuilt in place. Sketches carry no dimensions; the JSON and this script are the design.
# See ../light_box_notes.txt. Helpers copied from mindfulnest-hardware/cad/Squeeze/generate.
#
# Frame parts are modelled in the corner-local frame described in the code (not print orientation),
# so the exported meshes can be checked against the mock of the light. One part per run.
#
# Each run takes the build lock (a named mutex, Claude_SolidWorks_build) and waits up to -LockWaitS seconds for it,
# so two sessions driving the same SolidWorks take turns. -What none builds nothing: it only tests the lock and the attach.
param([string]$What = "gauge", [string]$ImgDir = "", [string]$StlTag = "print", [string]$StlParts = "corner_block_A,corner_block_B,bracket=bracket_A", [int]$LockWaitS = 300, [string]$Views = "")

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$outDir = Split-Path -Parent $here
$redist = "C:\Program Files\SOLIDWORKS Corp\SOLIDWORKS\api\redist"
$refs = @("$redist\SolidWorks.Interop.sldworks.dll", "$redist\SolidWorks.Interop.swconst.dll")

$code = @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using SolidWorks.Interop.sldworks;
using SolidWorks.Interop.swconst;

public static class Gen {
  static SldWorks sw; static ModelDoc2 doc; static StringBuilder log = new StringBuilder();
  static Dictionary<string, double> P; static List<string> PKeys;
  static Dictionary<string, string> planes = new Dictionary<string, string>();
  const double MM = 0.001;
  static double p(string k) { if (!P.ContainsKey(k)) throw new Exception("missing parameter " + k); return P[k]; }


  // ---------------------------------------------------------------- sketch helpers (model mm in)
  static double[] S(double[] m) {
    Sketch sk = (Sketch)doc.SketchManager.ActiveSketch;
    MathUtility mu = (MathUtility)sw.GetMathUtility();
    MathPoint q = (MathPoint)mu.CreatePoint(new double[] { m[0] * MM, m[1] * MM, m[2] * MM });
    q = (MathPoint)q.MultiplyTransform(sk.ModelToSketchTransform);
    return (double[])q.ArrayData;
  }
  static double[] V(double x, double y, double z) { return new double[] { x, y, z }; }
  static void Open(string plane) {
    doc.ClearSelection2(true);
    if (!doc.Extension.SelectByID2(plane, "PLANE", 0, 0, 0, false, 0, null, 0)) log.AppendLine("  !! could not select plane " + plane);
    doc.SketchManager.InsertSketch(true);
    doc.SketchManager.AddToDB = true;
  }
  static Feature Close(string name) {
    doc.SketchManager.AddToDB = false;
    doc.SketchManager.InsertSketch(true);
    Feature f = (Feature)doc.FeatureByPositionReverse(0);
    f.Name = name;
    return f;
  }
  static SketchSegment Ln(double[] a, double[] b) {
    double d = Math.Sqrt((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]) + (a[2] - b[2]) * (a[2] - b[2]));
    if (d < 1e-6) return null;
    double[] s = S(a), e = S(b);
    return (SketchSegment)doc.SketchManager.CreateLine(s[0], s[1], s[2], e[0], e[1], e[2]);
  }
  static int Turn(double[] s, double[] m, double[] e) { return ((m[0] - s[0]) * (e[1] - m[1]) - (m[1] - s[1]) * (e[0] - m[0])) > 0 ? 1 : -1; }
  static void EllArcM(double[] c, double[] maj, double[] min, double[] s, double[] m, double[] e) {
    double[] C = S(c), A = S(maj), B = S(min), a = S(s), M = S(m), b = S(e);
    object o = doc.SketchManager.CreateEllipticalArc(C[0], C[1], C[2], A[0], A[1], A[2], B[0], B[1], B[2], a[0], a[1], a[2], b[0], b[1], b[2], (short)Turn(a, M, b));
    if (o == null) log.AppendLine("  !! elliptical arc failed");
  }
  static void CircArcM(double[] c, double[] s, double[] m, double[] e) {
    double[] C = S(c), a = S(s), M = S(m), b = S(e);
    object o = doc.SketchManager.CreateArc(C[0], C[1], C[2], a[0], a[1], a[2], b[0], b[1], b[2], (short)Turn(a, M, b));
    if (o == null) log.AppendLine("  !! arc failed");
  }
  static void Circle(double[] c, double dia) {
    double[] C = S(c);
    if (doc.SketchManager.CreateCircleByRadius(C[0], C[1], C[2], dia / 2 * MM) == null) log.AppendLine("  !! circle failed");
  }
  static void Name(Feature f, string n) { if (f != null) f.Name = n; else log.AppendLine("  !! feature failed: " + n); }

  // ---------------------------------------------------------------- features
  static Feature ExtrudeMid(Feature sketch, double depth, bool cut) {
    doc.ClearSelection2(true);
    sketch.Select2(false, 0);
    if (cut) return (Feature)doc.FeatureManager.FeatureCut4(true, false, false, (int)swEndConditions_e.swEndCondMidPlane, 0, depth * MM, 0,
      false, false, false, false, 0, 0, false, false, false, false, false, true, true, true, true, false, (int)swStartConditions_e.swStartSketchPlane, 0, false, false);
    return (Feature)doc.FeatureManager.FeatureExtrusion3(true, false, false, (int)swEndConditions_e.swEndCondMidPlane, 0, depth * MM, 0,
      false, false, false, false, 0, 0, false, false, false, false, true, true, true, (int)swStartConditions_e.swStartSketchPlane, 0, false);
  }
  static Feature CutThrough(Feature sketch) {
    doc.ClearSelection2(true);
    sketch.Select2(false, 0);
    return (Feature)doc.FeatureManager.FeatureCut4(false, false, false, (int)swEndConditions_e.swEndCondThroughAll, (int)swEndConditions_e.swEndCondThroughAll, 0.01, 0.01,
      false, false, false, false, 0, 0, false, false, false, false, false, true, true, true, true, false, (int)swStartConditions_e.swStartSketchPlane, 0, false, false);
  }
  static Feature Revolve(Feature sketch, SketchSegment axis, bool half, bool cut) {
    doc.ClearSelection2(true);
    sketch.Select2(false, 0);
    SelectData sd = (SelectData)((SelectionMgr)doc.SelectionManager).CreateSelectData();
    sd.Mark = 16;
    axis.Select4(true, sd);
    return (Feature)doc.FeatureManager.FeatureRevolve2(true, true, false, cut, false, false,
      half ? (int)swEndConditions_e.swEndCondMidPlane : (int)swEndConditions_e.swEndCondBlind, 0, half ? Math.PI : 2 * Math.PI, 0,
      false, false, 0, 0, 0, 0, 0, true, true, true);
  }

  // offset reference planes, cached. idx 0: parallel to Right (x = v); 1: parallel to Top (y = v); 2: parallel to Front (z = v)
  static string PlaneAt(int idx, double v) {
    string[] bases = { "Right Plane", "Top Plane", "Front Plane" };
    if (Math.Abs(v) < 1e-6) return bases[idx];
    string key = "P" + "XYZ"[idx] + " " + v.ToString("F3");
    if (planes.ContainsKey(key)) return planes[key];
    for (int attempt = 0; attempt < 2; attempt++) {
      doc.ClearSelection2(true);
      doc.Extension.SelectByID2(bases[idx], "PLANE", 0, 0, 0, false, 0, null, 0);
      int opt = (int)swRefPlaneReferenceConstraints_e.swRefPlaneReferenceConstraint_Distance;
      bool flip = (v < 0) ^ (attempt == 1);
      if (flip) opt |= (int)swRefPlaneReferenceConstraints_e.swRefPlaneReferenceConstraint_OptionFlip;
      Feature f = (Feature)doc.FeatureManager.InsertRefPlane(opt, Math.Abs(v) * MM, 0, 0, 0, 0);
      if (f == null) { log.AppendLine("  !! plane failed " + key); continue; }
      RefPlane rp = (RefPlane)f.GetSpecificFeature2();
      double[] t = (double[])rp.Transform.ArrayData;
      double pos = t[9 + idx] / MM;
      if (Math.Abs(pos - v) < 1e-4) { f.Name = key; planes[key] = key; doc.ClearSelection2(true); return key; }
      doc.ClearSelection2(true); f.Select2(false, 0); doc.Extension.DeleteSelection2(0);
    }
    throw new Exception("could not place plane " + key);
  }

  // vertical cylinders: each entry {x, y, dia}; from z1 to z2
  static Feature Cyls(double[][] xyd, double z1, double z2, bool cut, string name) {
    double zm = (z1 + z2) / 2;
    Open(PlaneAt(2, zm));
    foreach (double[] c in xyd) Circle(V(c[0], c[1], zm), c[2]);
    Feature f = ExtrudeMid(Close(name + " sketch"), z2 - z1, cut);
    Name(f, name);
    return f;
  }
  // vertical prism from a closed polygon {x, y}; from z1 to z2
  static Feature Prism(double[][] xy, double z1, double z2, bool cut, string name) {
    double zm = (z1 + z2) / 2;
    Open(PlaneAt(2, zm));
    for (int i = 0; i < xy.Length; i++) { double[] a = xy[i], b = xy[(i + 1) % xy.Length]; Ln(V(a[0], a[1], zm), V(b[0], b[1], zm)); }
    Feature f = ExtrudeMid(Close(name + " sketch"), z2 - z1, cut);
    Name(f, name);
    return f;
  }

  // ---------------------------------------------------------------- document handling
  static bool OpenOrNew(string path) {
    planes.Clear();
    int e = 0, w = 0;
    if (System.IO.File.Exists(path)) {
      doc = (ModelDoc2)sw.OpenDoc6(path, (int)swDocumentTypes_e.swDocPART, (int)swOpenDocOptions_e.swOpenDocOptions_Silent, "", ref e, ref w);
      if (doc == null) { log.AppendLine("!! could not open " + path + " err " + e); return false; }
      doc = (ModelDoc2)sw.ActivateDoc3(doc.GetTitle(), false, (int)swRebuildOnActivation_e.swDontRebuildActiveDoc, ref e);
      List<Feature> kill = new List<Feature>();
      bool after = false;
      Feature f = (Feature)doc.FirstFeature();
      while (f != null) { if (after) kill.Add(f); if (f.GetTypeName2() == "OriginProfileFeature") after = true; f = (Feature)f.GetNextFeature(); }
      if (kill.Count > 0) {
        doc.ClearSelection2(true);
        foreach (Feature k in kill) k.Select2(true, 0);
        doc.Extension.DeleteSelection2((int)swDeleteSelectionOptions_e.swDelete_Absorbed | (int)swDeleteSelectionOptions_e.swDelete_Children);
      }
      object[] bodies = (object[])((PartDoc)doc).GetBodies2((int)swBodyType_e.swSolidBody, true);
      if (bodies != null && bodies.Length > 0) { log.AppendLine("!! could not clear " + path); return false; }
    } else {
      string tpl = sw.GetUserPreferenceStringValue((int)swUserPreferenceStringValue_e.swDefaultTemplatePart);
      doc = (ModelDoc2)sw.NewDocument(tpl, 0, 0, 0);
      if (doc == null) { log.AppendLine("!! NewDocument failed"); return false; }
    }
    return true;
  }
  static double finTransp = 0;
  static bool saddleViews = false;
  static void Finish(string path, string tag, double r, double g, double b, string imgDir, string view, int viewId) {
    doc.ClearSelection2(true);
    EquationMgr eq = (EquationMgr)doc.GetEquationMgr();
    foreach (string k in PKeys) eq.Add2(-1, "\"" + k + "\" = " + P[k].ToString("0.####") + "mm", false);
    // hide the construction planes and every sketch
    Feature pf = (Feature)doc.FirstFeature();
    while (pf != null) {
      if (pf.GetTypeName2() == "RefPlane" && planes.ContainsKey(pf.Name)) { doc.ClearSelection2(true); pf.Select2(false, 0); doc.BlankRefGeom(); }
      if (pf.GetTypeName2() == "ProfileFeature") { doc.ClearSelection2(true); pf.Select2(false, 0); doc.BlankSketch(); }
      Feature sf = (Feature)pf.GetFirstSubFeature();
      while (sf != null) { if (sf.GetTypeName2() == "ProfileFeature") { doc.ClearSelection2(true); sf.Select2(false, 0); doc.BlankSketch(); } sf = (Feature)sf.GetNextSubFeature(); }
      pf = (Feature)pf.GetNextFeature();
    }
    doc.ClearSelection2(true);
    doc.ForceRebuild3(false);
    doc.MaterialPropertyValues = new double[] { r, g, b, 1.0, 1.0, 0.2, 0.3, finTransp, 0.0 };
    // report
    object[] bodies = (object[])((PartDoc)doc).GetBodies2((int)swBodyType_e.swSolidBody, true);
    if (bodies == null) { log.AppendLine(tag + ": !! no body"); return; }
    double[] lo = { 1e9, 1e9, 1e9 }, hi = { -1e9, -1e9, -1e9 };
    foreach (object bo in bodies) { double[] bb = (double[])((Body2)bo).GetBodyBox(); for (int i = 0; i < 3; i++) { lo[i] = Math.Min(lo[i], bb[i]); hi[i] = Math.Max(hi[i], bb[i + 3]); } }
    MassProperty mp = (MassProperty)doc.Extension.CreateMassProperty();
    log.AppendLine(String.Format("{0}: bodies {1}  x {2:F1}..{5:F1}  y {3:F1}..{6:F1}  z {4:F1}..{7:F1}  volume {8:F1} cm3", tag, bodies.Length, lo[0] * 1000, lo[1] * 1000, lo[2] * 1000, hi[0] * 1000, hi[1] * 1000, hi[2] * 1000, mp.Volume * 1e6));
    int bad = 0;
    Feature f = (Feature)doc.FirstFeature();
    while (f != null) { bool warn; int ec = f.GetErrorCode2(out warn); if (ec != 0) { bad++; log.AppendLine("  !! " + (warn ? "warning" : "error") + " " + ec + " in feature " + f.Name); } f = (Feature)f.GetNextFeature(); }
    int e = 0, w = 0;
    bool ok = System.IO.File.Exists(path) && String.Equals(doc.GetPathName(), path, StringComparison.OrdinalIgnoreCase)
      ? doc.Save3((int)swSaveAsOptions_e.swSaveAsOptions_Silent, ref e, ref w)
      : doc.Extension.SaveAs(path, 0, (int)swSaveAsOptions_e.swSaveAsOptions_Silent, null, ref e, ref w);
    log.AppendLine(tag + ": saved " + ok + (e != 0 ? " err " + e : "") + (bad == 0 ? ", no feature errors" : ""));
    if (imgDir != "") {
      doc.ShowNamedView2(view, viewId); doc.ViewZoomtofit2(); doc.GraphicsRedraw2();
      doc.Extension.SaveAs(imgDir + "\\" + tag + ".jpg", 0, (int)swSaveAsOptions_e.swSaveAsOptions_Silent | (int)swSaveAsOptions_e.swSaveAsOptions_Copy, null, ref e, ref w);
      bool old = sw.GetUserPreferenceToggle((int)swUserPreferenceToggle_e.swSTLDontTranslateToPositive);
      sw.SetUserPreferenceToggle((int)swUserPreferenceToggle_e.swSTLDontTranslateToPositive, true);
      doc.Extension.SaveAs(imgDir + "\\" + tag + ".STL", 0, (int)swSaveAsOptions_e.swSaveAsOptions_Silent | (int)swSaveAsOptions_e.swSaveAsOptions_Copy, null, ref e, ref w);
      sw.SetUserPreferenceToggle((int)swUserPreferenceToggle_e.swSTLDontTranslateToPositive, old);
      if (footMode) {
        // the side of the foot that meets the lamp: square on, and from an angle
        doc.ShowNamedView2("*Bottom", 6); doc.ViewZoomtofit2(); doc.GraphicsRedraw2();
        doc.Extension.SaveAs(imgDir + "\\" + tag + "_lampside.jpg", 0, (int)swSaveAsOptions_e.swSaveAsOptions_Silent | (int)swSaveAsOptions_e.swSaveAsOptions_Copy, null, ref e, ref w);
        ((ModelView)doc.ActiveView).RotateAboutCenter(-0.85, 0.55); doc.ViewZoomtofit2(); doc.GraphicsRedraw2();
        doc.Extension.SaveAs(imgDir + "\\" + tag + "_lampside_oblique.jpg", 0, (int)swSaveAsOptions_e.swSaveAsOptions_Silent | (int)swSaveAsOptions_e.swSaveAsOptions_Copy, null, ref e, ref w);
        // the underside of the sole, with its mark (the *Top view looks along -y; the letter lies on its side in it)
        doc.ShowNamedView2("*Top", 5); doc.ViewZoomtofit2(); doc.GraphicsRedraw2();
        doc.Extension.SaveAs(imgDir + "\\" + tag + "_sole.jpg", 0, (int)swSaveAsOptions_e.swSaveAsOptions_Silent | (int)swSaveAsOptions_e.swSaveAsOptions_Copy, null, ref e, ref w);
      }
      if (saddleViews) {
        string[] nm = { "_top", "_under", "_end", "_side" }; string[] vw = { "*Front", "*Back", "*Right", "*Top" }; int[] id = { 1, 2, 4, 5 };
        for (int i = 0; i < nm.Length; i++) {
          doc.ShowNamedView2(vw[i], id[i]); doc.ViewZoomtofit2(); doc.GraphicsRedraw2();
          doc.Extension.SaveAs(imgDir + "\\" + tag + nm[i] + ".jpg", 0, (int)swSaveAsOptions_e.swSaveAsOptions_Silent | (int)swSaveAsOptions_e.swSaveAsOptions_Copy, null, ref e, ref w);
        }
        double[][] rot = { new double[] { -1.1, 0.5 }, new double[] { 1.1, 0.5 }, new double[] { -1.1, -0.5 }, new double[] { 1.1, -0.5 } };
        for (int i = 0; i < rot.Length; i++) {
          doc.ShowNamedView2("*Front", 1); ((ModelView)doc.ActiveView).RotateAboutCenter(rot[i][0], rot[i][1]); doc.ViewZoomtofit2(); doc.GraphicsRedraw2();
          doc.Extension.SaveAs(imgDir + "\\" + tag + "_oblique" + (i + 1) + ".jpg", 0, (int)swSaveAsOptions_e.swSaveAsOptions_Silent | (int)swSaveAsOptions_e.swSaveAsOptions_Copy, null, ref e, ref w);
        }
      }
    }
  }

  // ================================================================ light box v2 parts
  // Corner-local frame (mm): x = 0 on the side plane of the light, +x outward; y = 0 on the end of the
  // housing, +y outward past the end; z = 0 on the front edge of the lamp, +z toward the viewer.
  // Hand "A" is built as written; hand "B" is its mirror in x (sgn = -1).
  static double sgn = 1;
  static string SEP = System.IO.Path.DirectorySeparatorChar.ToString();
  static double[][] Rect(double x1, double y1, double x2, double y2) { return new double[][] { new double[] { x1, y1 }, new double[] { x2, y1 }, new double[] { x2, y2 }, new double[] { x1, y2 } }; }
  static double[][] MirXY(double[][] a) { double[][] r = new double[a.Length][]; for (int i = 0; i < a.Length; i++) r[i] = new double[] { sgn * a[i][0], a[i][1] }; return r; }
  static Feature PZ(double[][] xy, double z1, double z2, bool cut, string name) { return Prism(MirXY(xy), z1, z2, cut, name); }
  // prism along y from a closed polygon {x, z}
  static Feature PY(double[][] xz, double y1, double y2, bool cut, string name) {
    double ym = (y1 + y2) / 2;
    Open(PlaneAt(1, ym));
    for (int i = 0; i < xz.Length; i++) { double[] a = xz[i], b = xz[(i + 1) % xz.Length]; Ln(V(sgn * a[0], ym, a[1]), V(sgn * b[0], ym, b[1])); }
    Feature f = ExtrudeMid(Close(name + " sketch"), y2 - y1, cut);
    Name(f, name);
    return f;
  }
  // prism along x from a closed polygon {y, z}
  static Feature PX(double[][] yz, double x1, double x2, bool cut, string name) {
    double xm = sgn * (x1 + x2) / 2;
    Open(PlaneAt(0, xm));
    for (int i = 0; i < yz.Length; i++) { double[] a = yz[i], b = yz[(i + 1) % yz.Length]; Ln(V(xm, a[0], a[1]), V(xm, b[0], b[1])); }
    Feature f = ExtrudeMid(Close(name + " sketch"), Math.Abs(x2 - x1), cut);
    Name(f, name);
    return f;
  }
  // cylinders along x: each entry {y, z, dia}
  static Feature CX(double[][] yzd, double x1, double x2, bool cut, string name) {
    double xm = sgn * (x1 + x2) / 2;
    Open(PlaneAt(0, xm));
    foreach (double[] c in yzd) Circle(V(xm, c[0], c[1]), c[2]);
    Feature f = ExtrudeMid(Close(name + " sketch"), Math.Abs(x2 - x1), cut);
    Name(f, name);
    return f;
  }
  // round cut about an axis along x through (yc, zc): the profile is {x, radius} points in order, closed along the axis
  static Feature RevCutX(double yc, double zc, double[][] xr, string name) {
    Open(PlaneAt(2, zc));
    int n = xr.Length;
    SketchSegment axis = Ln(V(sgn * xr[n - 1][0], yc, zc), V(sgn * xr[0][0], yc, zc));
    Ln(V(sgn * xr[0][0], yc, zc), V(sgn * xr[0][0], yc + xr[0][1], zc));
    for (int i = 0; i + 1 < n; i++) Ln(V(sgn * xr[i][0], yc + xr[i][1], zc), V(sgn * xr[i + 1][0], yc + xr[i + 1][1], zc));
    Ln(V(sgn * xr[n - 1][0], yc + xr[n - 1][1], zc), V(sgn * xr[n - 1][0], yc, zc));
    Feature f = Revolve(Close(name + " sketch"), axis, false, true);
    Name(f, name);
    return f;
  }
  // round cut about an axis lying in the plane y = yc: from (ax, az) along unit (nx, nz) for len, radius r
  static Feature RevCutY(double yc, double ax, double az, double nx, double nz, double len, double r, string name) {
    double dx = -nz, dz = nx;
    Open(PlaneAt(1, yc));
    double[] a0 = V(sgn * ax, yc, az), a1 = V(sgn * (ax + len * nx), yc, az + len * nz);
    double[] b1 = V(sgn * (ax + len * nx + r * dx), yc, az + len * nz + r * dz), b0 = V(sgn * (ax + r * dx), yc, az + r * dz);
    SketchSegment axis = Ln(a0, a1); Ln(a1, b1); Ln(b1, b0); Ln(b0, a0);
    Feature f = Revolve(Close(name + " sketch"), axis, false, true);
    Name(f, name);
    return f;
  }
  static Feature RevCutYAdd(double yc, double ax, double az, double nx, double nz, double len, double r, string name) {
    double dx = -nz, dz = nx;
    Open(PlaneAt(1, yc));
    double[] a0 = V(sgn * ax, yc, az), a1 = V(sgn * (ax + len * nx), yc, az + len * nz);
    double[] b1 = V(sgn * (ax + len * nx + r * dx), yc, az + len * nz + r * dz), b0 = V(sgn * (ax + r * dx), yc, az + r * dz);
    SketchSegment axis = Ln(a0, a1); Ln(a1, b1); Ln(b1, b0); Ln(b0, a0);
    Feature f = Revolve(Close(name + " sketch"), axis, false, false);
    Name(f, name);
    return f;
  }

  // Find an edge or face by geometry (picking by coordinates goes through the view and misses hidden ones).
  static bool Pick(double[] q, bool face, bool append, int mark, string name) {
    object[] bodies = (object[])((PartDoc)doc).GetBodies2((int)swBodyType_e.swSolidBody, true);
    double x = sgn * q[0] * MM, y = q[1] * MM, z = q[2] * MM, best = 1e9; object hit = null;
    if (bodies != null) foreach (Body2 bd in bodies) {
      object[] ents = (object[])(face ? bd.GetFaces() : bd.GetEdges());
      if (ents == null) continue;
      foreach (object o in ents) {
        double[] c = (double[])(face ? ((Face2)o).GetClosestPointOn(x, y, z) : ((Edge)o).GetClosestPointOn(x, y, z));
        if (c == null) continue;
        double dd = Math.Sqrt((c[0] - x) * (c[0] - x) + (c[1] - y) * (c[1] - y) + (c[2] - z) * (c[2] - z));
        if (dd < best) { best = dd; hit = o; }
      }
    }
    if (hit == null || best > 0.05 * MM) { log.AppendLine(String.Format("  !! {0}: no {1} at {2:F1}, {3:F1}, {4:F1} (nearest {5:F2} mm away)", name, face ? "face" : "edge", q[0], q[1], q[2], best / MM)); return false; }
    SelectData sd = (SelectData)((SelectionMgr)doc.SelectionManager).CreateSelectData();
    sd.Mark = mark;
    return ((Entity)hit).Select4(append, sd);
  }
  // fillet the edges that pass through the given model points {x, y, z} (x is mirrored for hand B). Concave or convex.
  static bool filChain = false;   // true: the fillet runs on along tangent edges
  static Feature FilC(double r, string name, params double[][] pts) { filChain = true; Feature f = Fil(r, name, pts); filChain = false; return f; }
  // 45 deg chamfer on the edges through the given points (for corners that touch the bed, where a round would overhang)
  static bool chamChain = false;
  static Feature ChamC(double w, string name, params double[][] pts) { chamChain = true; Feature f = ChamE(w, name, pts); chamChain = false; return f; }
  static Feature ChamE(double w, string name, params double[][] pts) {
    doc.ClearSelection2(true);
    int n = 0;
    foreach (double[] q in pts) if (Pick(q, false, true, 0, name)) n++;
    if (n == 0) return null;
    Feature f = (Feature)doc.FeatureManager.InsertFeatureChamfer(chamChain ? 4 : 0, 1, w * MM, Math.PI / 4, 0, 0, 0, 0);
    Name(f, name);
    return f;
  }
  static Feature Fil(double r, string name, params double[][] pts) {
    doc.ClearSelection2(true);
    int n = 0;
    foreach (double[] q in pts) if (Pick(q, false, true, 1, name)) n++;
    if (n == 0) return null;
    Feature f = (Feature)doc.FeatureManager.FeatureFillet3(filChain ? 195 : 194, r * MM, 0, 0, 0, 0, 0, null, null, null, null, null, null, null);
    Name(f, name);
    return f;
  }
  // Try-out: make each set of edges a fillet in turn, say which worked, then take them all away again. For finding out
  // which corners SolidWorks will round together without a five-minute rebuild for every guess.
  static void TrySeq(string label, double r, params double[][][] sets) { double[] rr = new double[sets.Length]; for (int i = 0; i < rr.Length; i++) rr[i] = r; TrySeqR(label, rr, false, sets); }
  static void TrySeqR(string label, double[] rr, bool chain, params double[][][] sets) {
    List<Feature> made = new List<Feature>(); StringBuilder sb = new StringBuilder();
    int mark = log.Length, k = 0;
    foreach (double[][] pts in sets) {
      doc.ClearSelection2(true);
      int n = 0;
      foreach (double[] q in pts) if (Pick(q, false, true, 1, "try")) n++;
      Feature f = n == pts.Length ? (Feature)doc.FeatureManager.FeatureFillet3(chain ? 195 : 194, rr[k] * MM, 0, 0, 0, 0, 0, null, null, null, null, null, null, null) : null;
      sb.Append(" r" + rr[k].ToString("0.0") + (f != null ? " ok" : (n < pts.Length ? " PICK(" + n + "/" + pts.Length + ")" : " FAIL")));
      if (f != null) made.Add(f);
      k++;
    }
    log.Length = mark;
    log.AppendLine("  try " + label + (chain ? " (chain)" : "") + ":" + sb);
    for (int i = made.Count - 1; i >= 0; i--) { doc.ClearSelection2(true); made[i].Select2(false, 0); doc.Extension.DeleteSelection2((int)swDeleteSelectionOptions_e.swDelete_Absorbed); }
  }
  // every edge that passes within rad of the model point: its two ends (model mm, x as hand A)
  static void EdgesNear(string label, double[] q, double rad) {
    object[] bodies = (object[])((PartDoc)doc).GetBodies2((int)swBodyType_e.swSolidBody, true);
    double x = sgn * q[0] * MM, y = q[1] * MM, z = q[2] * MM;
    log.AppendLine(String.Format("  edges within {0:F1} of {1} ({2:F2}, {3:F2}, {4:F2}):", rad, label, q[0], q[1], q[2]));
    if (bodies != null) foreach (Body2 bd in bodies) foreach (object o in (object[])bd.GetEdges()) {
      Edge ed = (Edge)o; double[] c = (double[])ed.GetClosestPointOn(x, y, z);
      if (c == null) continue;
      double dd = Math.Sqrt((c[0] - x) * (c[0] - x) + (c[1] - y) * (c[1] - y) + (c[2] - z) * (c[2] - z)) / MM;
      if (dd > rad) continue;
      Vertex v0 = (Vertex)ed.GetStartVertex(), v1 = (Vertex)ed.GetEndVertex();
      double[] a0 = v0 == null ? null : (double[])v0.GetPoint(), a1 = v1 == null ? null : (double[])v1.GetPoint();
      log.AppendLine(String.Format("    {0:F2} away: {1} -> {2}", dd,
        a0 == null ? "closed" : String.Format("({0:F2}, {1:F2}, {2:F2})", sgn * a0[0] / MM, a0[1] / MM, a0[2] / MM),
        a1 == null ? "closed" : String.Format("({0:F2}, {1:F2}, {2:F2})", sgn * a1[0] / MM, a1[1] / MM, a1[2] / MM)));
    }
  }
  // 45 deg chamfer round the face that contains the model point (the bed face of a print)
  static Feature Cham(double w, string name, double[] q) {
    doc.ClearSelection2(true);
    if (!Pick(q, true, false, 0, name)) return null;
    Feature f = (Feature)doc.FeatureManager.InsertFeatureChamfer(4, 1, w * MM, Math.PI / 4, 0, 0, 0, 0);
    Name(f, name);
    return f;
  }

  class Lay {
    public double zf, zFront, zRearIn, zRearOut, zb, zSeat, zTop, zScrew, zLeg, zLip;
    public double webInX, webOutX, bumpX, tipX, webInY, webOutY, bumpY, tipY;
    public double xe, ys, yi, slopeAng, dX, dZ, nX, nZ, cX, cZ, jog;
  }
  static Lay L() {
    Lay a = new Lay();
    a.zf = p("gap") + p("diffT");                       // inside of the front leg of the channel = diffuser front
    a.zFront = a.zf + p("chanFloor");
    a.zRearIn = a.zf - p("chanSlotW");
    a.zRearOut = a.zRearIn - p("chanFloor");
    a.zb = a.zRearIn + p("tongueClrZ");                 // underside of block and tongues
    a.zSeat = p("gap") - p("seatClr");                  // top of tongues and body: the back of the diffuser rests here
    a.zTop = a.zFront + p("proud");
    a.zScrew = (a.zRearOut + a.zSeat) / 2;                // middle of the block body, which now runs back to the channel's rear face
    a.zLeg = a.zTop - p("legBelowFront");                // top of the bracket leg, short of the front face of the corner cap
    a.zLip = a.zf + p("lipClr");                         // underside of the lip over the front of the diffuser corner
    a.webInX = (p("diffW") + 2 * p("edgeW") - p("lightW")) / 2;
    a.webOutX = a.webInX + p("chanFloor"); a.bumpX = a.webOutX + p("proud"); a.tipX = a.webInX - p("chanSlotDepth");
    a.webInY = (p("diffL") + 2 * p("edgeL") - p("lightL")) / 2;
    a.webOutY = a.webInY + p("chanFloor"); a.bumpY = a.webOutY + p("proud"); a.tipY = a.webInY - p("chanSlotDepth");
    a.xe = a.webOutX - p("armEnd"); a.ys = a.webOutY - p("armSide");
    a.yi = -p("insFromEnd");
    double rise = p("lightWingDepth") - p("lightSideFlat"), len = p("lightSlopeLen"), run = Math.Sqrt(len * len - rise * rise);
    a.dX = -run / len; a.dZ = -rise / len;              // down the angled face, away from the side-flat bend
    a.nX = -a.dZ; a.nZ = a.dX;                          // out of the angled face
    a.slopeAng = Math.Atan2(rise, run) * 180 / Math.PI;
    a.cX = p("insUpSlope") * a.dX; a.cZ = -p("lightSideFlat") + p("insUpSlope") * a.dZ;
    a.jog = a.bumpX;                                    // the bracket leg lies on the outside face of the corner cap
    return a;
  }
  static void LayoutReport(Lay a) {
    log.AppendLine(String.Format("  layout: frame outside {0:F1} x {1:F1}; channel z {2:F2}..{3:F2}; diffuser z {4:F2}..{5:F2}",
      p("lightW") + 2 * a.webOutX, p("lightL") + 2 * a.webOutY, a.zRearOut, a.zFront, p("gap"), a.zf));
    log.AppendLine(String.Format("  frame proud of light: side {0:F2}, end {1:F2}; angled face {2:F1} deg; insert at x {3:F1}, y {4:F1}, z {5:F1}",
      a.webOutX, a.webOutY, a.slopeAng, a.cX, a.yi, a.cZ));
    log.AppendLine(String.Format("  CUT LENGTHS: side channels {0:F1} mm ({1:F3} in), end channels {2:F1} mm ({3:F3} in)",
      p("lightL") + 2 * a.webOutY - 2 * p("armSide"), (p("lightL") + 2 * a.webOutY - 2 * p("armSide")) / 25.4,
      p("lightW") + 2 * a.webOutX - 2 * p("armEnd"), (p("lightW") + 2 * a.webOutX - 2 * p("armEnd")) / 25.4));
    double tt = a.zSeat - a.zb;
    log.AppendLine(String.Format("  tongue: {0:F2} thick (slot {1:F2} - diffuser {2:F2} - clearances), {3:F2} deep in the slot, {4:F0} long",
      tt, p("chanSlotW"), p("diffT"), a.webInX - p("tongueClrX") - a.tipX, p("tongueLen")));
    if (tt < 6) log.AppendLine("  !! tongue under 6 mm thick");
    if (a.webOutX < 0.5) log.AppendLine("  !! frame is not proud of the side of the light: bracket joggle under 0.5");
    if (a.zb < 8) log.AppendLine("  !! frame back is under 8 mm from the lamp front");
  }

  // ---------------------------------------------------------------- corner block: joins two channels, seats the diffuser corner
  static void BuildBlock(string path, string imgDir, string tag) {
    // A corner CAP: the same C section as the channel, a size bigger on the outside and the front, flush at the back.
    // The channel ends butt against its arms; its tongues go into their slots; the diffuser corner is inside it, hidden.
    // From the front only the inner rectangle of the diffuser shows. The bracket leg screws to its outside face.
    // Prints standing on that outside face (x = bumpX down), so the slot for the sheet is vertical: no support in it.
    if (!OpenOrNew(path)) return;
    Lay a = L(); LayoutReport(a);
    double lt = p("tongueLen"), tx = a.webInX - p("tongueClrX"), ty = a.webInY - p("tongueClrX");
    double[][] ell = new double[][] { new double[] { a.bumpX, a.bumpY }, new double[] { a.xe, a.bumpY }, new double[] { a.xe, a.tipY }, new double[] { a.tipX, a.tipY },
      new double[] { a.tipX, a.ys }, new double[] { a.bumpX, a.ys } };
    PZ(ell, a.zRearOut, a.zSeat, false, "body");
    PZ(Rect(a.tipX, a.ys - lt, tx, a.ys + 1), a.zb, a.zSeat, false, "side tongue");
    PZ(Rect(a.xe - lt, a.tipY, a.xe + 1, ty), a.zb, a.zSeat, false, "end tongue");
    PZ(new double[][] { new double[] { a.bumpX, a.bumpY }, new double[] { a.xe, a.bumpY }, new double[] { a.xe, a.webInY }, new double[] { a.webInX, a.webInY },
      new double[] { a.webInX, a.ys }, new double[] { a.bumpX, a.ys } }, a.zRearOut, a.zTop, false, "web");
    PZ(ell, a.zLip, a.zTop, false, "lip");
    // M3 heat-set inserts, in from the outside face: along the build direction of the print, the good way for an insert
    double sp = p("brkScrewSpan") / 2;
    // The hole is McMaster's for 94180A333, as their page words it (read Dec 1 2026): "Use a drill bit to create a straight hole,
    // then taper the top half", drill No. 13, taper 8 deg. So: straight insHoleBotD (4.70) all the way down, opened at 8 deg
    // included over the top insTaperLen (3.2, half the insert) to 5.15 at the mouth. From Nov 25 to Dec 1 the taper ran the whole
    // length of the insert (5.60 at the mouth), which left the knurls about half the bite. A 45 deg chamfer on the mouth takes
    // the first-layer squash (the mouth is on the bed).
    // insHoleComp is added to every diameter of the hole: the size the hole should COME OUT, over the catalogue hole (0.2: the
    // coupon's middle hole, Dec 1 2026). printHoleComp is what the print closes a hole in by, per side: drawn that much bigger
    // again, in place of the slicer's X-Y hole compensation (which Bambu Studio will not combine with fuzzy skin). 0.15 a side
    // is plain PETG; carbon-fibre PETG wants 0. With it in the drawing the slicer's hole compensation must be OFF.
    { double pc = 2 * p("printHoleComp"), cmp = p("insHoleComp") + pc, il = p("insTaperLen"), rb = (p("insHoleBotD") + cmp) / 2, tn = Math.Tan(p("insTaperDeg") / 2 * Math.PI / 180), rt = rb + il * tn, mc = p("insMouthCham"), dp = p("pilotDepth");
      InsHole(a.bumpX, a.yi - sp, a.zScrew, cmp, "insert hole 1");
      InsHole(a.bumpX, a.yi + sp, a.zScrew, cmp, "insert hole 2");
      if (cmp != 0) log.AppendLine(String.Format("  insert holes: every diameter drawn {0:F2} over the catalogue hole: {1:F2} wanted (insHoleComp) + {2:F2} for the print closing in (printHoleComp {3:F2} a side)", cmp, cmp - pc, pc, pc / 2));
      if (pc != 0) log.AppendLine(String.Format("  insert holes: SLICER X-Y HOLE COMPENSATION OFF for this file. Expected as printed: {0:F2} straight; drawn {1:F2}", p("insHoleBotD") + cmp - pc, p("insHoleBotD") + cmp));
      double wall = Math.Min(a.zScrew - rt - a.zRearOut, a.zSeat - a.zScrew - rt);
      log.AppendLine(String.Format("  insert holes: tapered {0:F1} deg, {1:F2} dia at the mouth to {2:F2} at {3:F1} deep, then straight to {4:F1}; mouth chamfer {5:F1}; print to size, no drilling",
        p("insTaperDeg"), 2 * rt, 2 * rb, il, dp, mc));
      log.AppendLine(String.Format("  insert holes: {0:F2} of plastic front and back at the mouth; {1:F1} beyond the hole end", wall, a.bumpX - dp - a.tipX));
      if (wall < 2.3) log.AppendLine("  !! under 2.3 mm of plastic beside the insert holes");
      if (p("pilotDepth") < p("insLen") + 1.0) log.AppendLine("  !! insert hole under 1 mm deeper than the insert");
      if (a.bumpX - p("pilotDepth") < a.tipX + 2) log.AppendLine("  !! insert hole nearly through the block");
      if (a.yi - p("brkW") / 2 < a.ys + 1) log.AppendLine("  !! bracket runs off the end of the side arm"); }
    // ---- corners
    {
      double rc = p("cornerR"), cc = 0.586 * rc, zm = (a.zRearOut + a.zTop) / 2;
      // Bumper corner: a round would be tangent to the bed where the print starts, so it begins as a 45 deg chamfer on the
      // bed side and runs into the radius (chamfer 0.586 R, then R on its upper edge: the arc ends R from the corner).
      ChamE(cc, "bumper corner, bed side", V(a.bumpX, a.bumpY, zm));
      Fil(rc, "bumper corner", V(a.bumpX - cc, a.bumpY, zm));
      // Sheet corner relief. This corner used to carry a fillet (rimInR): the sharp tip of the sheet rode up on it and stopped the
      // cap about 0.3 short of the sheet edges, with the tip jammed and no room to grow. Now a round pocket centred on the corner,
      // the height of the sheet slot only, so the cap can seat on both edges and the tip touches nothing.
      { double rr = p("sheetReliefR"), lig = (a.bumpX - a.webInX) * Math.Sqrt(2) - rc * (Math.Sqrt(2) - 1) - rr;
        Cyls(new double[][] { new double[] { sgn * a.webInX, a.webInY, 2 * rr } }, a.zSeat, a.zLip, true, "sheet corner relief");
        log.AppendLine(String.Format("  sheet corner relief: R {0:F1} round pocket on the inside corner of the web, slot height only; tip of the sheet {1:F2} from its wall as designed, {0:F1} with the cap hard on both edges; about {2:F1} of web left on the diagonal",
          rr, Math.Sqrt(p("edgeW") * p("edgeW") + p("edgeL") * p("edgeL")) + rr, lig));
        if (lig < 1.8) log.AppendLine("  !! under 1.8 mm of web left behind the sheet corner relief"); }
      Fil(p("revealR"), "reveal corner", V(a.tipX, a.tipY, (a.zLip + a.zTop) / 2));
      Fil(p("revealR"), "body inside corner", V(a.tipX, a.tipY, (a.zRearOut + a.zSeat) / 2));
      ChamE(1.5, "arm ends", V(a.bumpX, a.ys, zm), V(a.xe, a.bumpY, zm));
      double zt = (a.zb + a.zSeat) / 2;
      ChamE(1.2, "tongue lead-in", V(tx, a.ys - lt, zt), V(a.tipX, a.ys - lt, zt), V(a.xe - lt, ty, zt), V(a.xe - lt, a.tipY, zt));
      Cham(p("frontCham"), "front face chamfer", V((a.tipX + a.bumpX) / 2, a.ys + 6, a.zTop));
      Cham(p("bedChamSmall"), "back face chamfer", V((a.tipX + a.bumpX) / 2, a.ys + 6, a.zRearOut));
      log.AppendLine(String.Format("  corner cap: web {0:F2} thick, lip {1:F2} thick over the sheet, body {2:F2}; slot for the sheet {3:F2} (sheet {4:F2}); front {5:F1} proud of the channel, back flush",
        a.bumpX - a.webInX, a.zTop - a.zLip, a.zSeat - a.zRearOut, a.zLip - a.zSeat, p("diffT"), p("proud")));
      log.AppendLine(String.Format("  sheet corner goes {0:F1} / {1:F1} under the lip; reveal lines up with the channel leg tips", a.webInX - p("edgeW") - a.tipX, a.webInY - p("edgeL") - a.tipY));
      log.AppendLine(String.Format("  prints on its outside face: {0:F0} tall; side tongue hangs {1:F1} above the bed for {2:F0} mm (support there, nowhere else)", a.bumpX - (a.xe - lt), a.bumpX - tx, lt));
    }
    Finish(path, tag, 0.15, 0.2, 0.35, imgDir, "*Isometric", 7);
  }

  // ---------------------------------------------------------------- bracket: frame corner to the M6 insert on the angled face
  static bool footMode = false;
  // A letter sunk into the underside of the foot's sole, which is the table plane y = Yb(z) and the bed face of the print.
  // Read from below: u to the right is +z (toward the front of the lamp), v up the letter is +x on hand A. Hand B is built
  // mirrored in x, so v is turned round for it and the letter still reads the right way. Strokes are plain cuts, each
  // with its floor parallel to the table; the leg of the R is one prism with a level floor (a little deeper at one end).
  static void SoleMark(char ch, double xc, double zc, double h, double st, double d) {
    double w = h * 2 / 3, z0 = zc - w / 2, mb = h * 0.43;
    List<double[]> rc = new List<double[]>();                       // u1, v1, u2, v2
    rc.Add(new double[] { 0, 0, st, h });                           // stem
    if (ch == 'L') rc.Add(new double[] { 0, 0, w, st });
    else {
      rc.Add(new double[] { 0, h - st, w, h });                     // top of the bowl
      rc.Add(new double[] { 0, mb, w, mb + st });                   // bottom of the bowl
      rc.Add(new double[] { w - st, mb, w, h });                    // right side of the bowl
    }
    int i = 0;
    foreach (double[] q in rc) {
      double z1 = z0 + q[0], z2 = z0 + q[2];
      PX(new double[][] { new double[] { Yb(z1) - d, z1 }, new double[] { Yb(z2) - d, z2 }, new double[] { Yb(z2) + 1, z2 }, new double[] { Yb(z1) + 1, z1 } },
        xc + sgn * (q[1] - h / 2), xc + sgn * (q[3] - h / 2), true, "mark " + ch + " stroke " + (++i));
    }
    if (ch == 'R') {
      double lw = st * 1.25, u1 = st + 0.4, vt = mb + 0.3;          // leg: from under the bowl down to the bottom right
      PY(new double[][] { new double[] { xc + sgn * (vt - h / 2), z0 + u1 }, new double[] { xc + sgn * (vt - h / 2), z0 + u1 + lw },
        new double[] { xc + sgn * (0 - h / 2), z0 + w }, new double[] { xc + sgn * (0 - h / 2), z0 + w - lw } },
        Yb(z0 + u1) - d, Yb(z0 + w) + 1, true, "mark R leg");
    }
  }
  // Second moment of a stack of rectangles { width, y0, y1 } about their common centroid, and the greatest distance from it.
  static double[] SectI(params double[][] rc) {
    double A = 0, m = 0, top = 0;
    foreach (double[] q in rc) { double h = q[2] - q[1]; if (h <= 0) continue; A += q[0] * h; m += q[0] * h * (q[1] + q[2]) / 2; top = Math.Max(top, q[2]); }
    double c = m / A, I = 0;
    foreach (double[] q in rc) { double h = q[2] - q[1]; if (h <= 0) continue; I += q[0] * h * h * h / 12 + q[0] * h * Math.Pow((q[1] + q[2]) / 2 - c, 2); }
    return new double[] { I, Math.Max(c, top - c) };
  }
  // The lamp leans back leanDeg. In the lamp's own frame the table is then a plane that drops toward the front:
  // y of the table under a point at z. The sole is footTailT thick at its tail and grows forward.
  // Dec 14 2026 (Robert: add material rather than cut away at the foot): the two pads are ADDED under the sole, soleRelief
  // thick, so the table is that much further down and the sole between the pads keeps its full thickness. The lamp stands
  // soleRelief higher than on the feet before this. With soleRelief 0 this is the flat-soled foot again.
  static double Yb(double z) { return p("footEndClr") + p("footTailT") + p("soleRelief") + (z + p("lightH") + p("footBack")) * Math.Tan(p("leanDeg") * Math.PI / 180); }
  static void BuildBracket(string path, string imgDir, string tag) {
    if (!OpenOrNew(path)) return;
    Lay a = L();
    double t = p("brkT"), tp = p("padT"), lp = p("padLen"), bw = p("brkW"), sf = p("lightSideFlat");
    double y1 = a.yi - bw / 2, y2 = a.yi + bw / 2;
    // FOOT, Dec 15 2026: its leg and pad are footLegUp wider at the edge away from the sole (the top of the print). The
    // 2 mm round that now runs along that edge of the outer face took 2 of the 3.1 between the upper M3 hole and the
    // edge (Robert saw it in the assembly). Material is added, not taken from the round. The holes stay where the cap has them.
    if (footMode) y1 -= p("footLegUp");
    double zJ = a.zb - p("jogBelow") - a.jog;
    double sc = p("sideClr");                                       // air between the leg and the side flat: the M6 seats the pad, the leg floats
    if (sc > a.jog - 0.3) log.AppendLine("  !! side clearance leaves no joggle");
    double ex = lp * a.dX, ez = -sf + lp * a.dZ;                      // far end of the pad on the angled face
    double ox = tp * a.nX, oz = -sf + tp * a.nZ;                      // pad outer line passes through here, direction d
        // Inside corner at the bend: a round relief, not a sharp notch (the first print cracked from the sharp corner
    // when the angle was opened by hand). It also keeps the corner off the radius of the sheet-metal bend.
    double rr = p("cornerRelR"), kb = p("cornerRelBack");
    double p0x = sc, p0z = -sf + sc * a.dZ / a.dX;
    double bl = Math.Sqrt(a.dX * a.dX + (1 + a.dZ) * (1 + a.dZ)), bX = a.dX / bl, bZ = (1 + a.dZ) / bl;   // bisector, pointing into the housing
    double crx = p0x - kb * bX, crz = p0z - kb * bZ, db = bZ;                                             // relief centre, inside the plastic; db = d.b = u.b
    double sm = -kb * db + Math.Sqrt(kb * kb * db * db - kb * kb + rr * rr);                              // mouth: this far along each face from the corner
    double aX = p0x + sm * a.dX - crx, aZ = p0z + sm * a.dZ - crz;
    double wX = -bZ, wZ = bX; if (aX * wX + aZ * wZ < 0) { wX = -wX; wZ = -wZ; }   // so the arc runs from the pad face round to the leg face
    double phi = Math.Acos(Math.Max(-1, Math.Min(1, -(aX * bX + aZ * bZ) / rr)));
    List<double[]> prof = new List<double[]>();
    int ns = 14;
    for (int i = 0; i <= ns; i++) { double th = -phi + 2 * phi * i / ns; prof.Add(new double[] { crx + rr * (-Math.Cos(th) * bX - Math.Sin(th) * wX), crz + rr * (-Math.Cos(th) * bZ - Math.Sin(th) * wZ) }); }
    double xo = a.jog + t, so = (xo - ox) / a.dX, zO2 = oz + so * a.dZ;   // leg outer face runs straight down to the pad: no outside joggle, a thicker leg
    prof.Add(new double[] { sc, zJ + sc }); prof.Add(new double[] { a.jog, zJ + a.jog }); prof.Add(new double[] { a.jog, a.zLeg });
    prof.Add(new double[] { xo, a.zLeg }); prof.Add(new double[] { xo, zO2 });
    prof.Add(new double[] { ex + tp * a.nX, ez + tp * a.nZ }); prof.Add(new double[] { ex, ez });
    { double diag = Math.Sqrt((xo - p0x) * (xo - p0x) + (zO2 - p0z) * (zO2 - p0z));
      log.AppendLine(String.Format("  corner relief: r {0:F1}, mouth {1:F2} along each face, {2:F2} deep; plastic left across the corner about {3:F1}", rr, sm, kb + rr, diag - kb - rr));
      if (diag - kb - rr < 5.5) log.AppendLine("  !! under 5.5 mm of plastic across the bend"); }
    PY(prof.ToArray(),
      y1, y2, false, "leg and pad");
    // relief over the sheet-metal screw head on the side flat near the end of the housing
    // A pocket on the inside of the leg, relDepth deep, open at the edge of the bracket.
    // FOOT: one pocket, at the edge toward the end of the lamp, cut here (the foot leg stands footClr off the housing).
    // TOP BRACKET: the same pocket at BOTH edges, with round ends, cut further down after the edge chamfers. That makes the
    // top bracket the same about its middle: ONE PART, which goes on either side of the lamp (Dec 14 2026). Until then
    // there were two hands, mirror images that differed only by a pocket on the hidden face. Hand A turned end for end
    // went on in hand B's place: same outline, same holes, plain edge hard against the screw head. That is how the first
    // lamp was assembled (Robert found it, and asked why there were two hands at all). For a few hours that day the
    // relief was a notch right through the leg, so that it showed; with one part there is nothing to tell apart.
    double nr = (p("relZfar") - p("relZnear")) / 2, nz = -(p("relZfar") + p("relZnear")) / 2, rdx = sc + p("relDepth");
    if (footMode) PX(Rect(y2 - p("relLen"), -p("relZfar"), y2 + 1, -p("relZnear")), -1, rdx, true, "screw head relief");
    // the head it clears: centre headFromEnd from the end of the housing, headBack behind the front, dia headD, height headH
    { double m1 = (-p("headFromEnd") - p("headD") / 2) - (y2 - p("relLen")), m2 = p("relZfar") - (p("headBack") + p("headD") / 2), m3 = (p("headBack") - p("headD") / 2) - p("relZnear"), m4 = sc + p("relDepth") - p("headH");
      // ASSUMED, not measured: the head stands on the lens-frame lap where the lap reaches it, so its top is stripT higher than headH
      double lapUnder = p("headBack") - p("headD") / 2 < p("stripW") + p("stripBack") ? p("stripT") : 0; m4 -= lapUnder;
      if (footMode) {
        log.AppendLine(String.Format("  screw head relief margins: along length {0:F1}, toward bend {1:F1}, toward front {2:F1}, depth {3:F1} (head {4:F1} + lap {5:F1} under it; the foot leg stands {6:F1} off the housing as well)",
          m1, m2, m3, m4, p("headH"), lapUnder, p("footClr") + 0.3 - sc));
        if (m1 < 1 || m2 < 1.5 || m3 < 1.5 || m4 + p("footClr") + 0.3 - sc < 0.5) log.AppendLine("  !! screw head relief is too tight");
      } else {
        double f6 = (p("m6Clr") - 6.0) / 2, rl = p("relLen"), tl = xo - sc, tr = tl - p("relDepth"), armN = a.zScrew - nz;
        double zN = ((bw - 2 * rl) * tl * tl + 2 * rl * tr * tr) / 6, sgN = p("knockN") * armN / zN;
        log.AppendLine(String.Format("  ONE PART for both top corners: the same about its middle, a screw head relief at EACH edge. Pocket {0:F0} wide, {1:F1} into the edge, {2:F1} deep, round end.",
          2 * nr, rl, p("relDepth")));
        log.AppendLine(String.Format("  screw head relief: head as measured (centre {0:F1} from the end): bracket can move {1:F1} toward the end before the pocket meets it; the M6 lets it move {2:F1}. Clear at the sides by {3:F1}.",
          p("headFromEnd"), m1, f6, Math.Min(m2, m3)));
        log.AppendLine(String.Format("  screw head relief: depth margin {0:F1} if the head ({1:F1}) stands on the lap ({2:F1}, ASSUMED). The first brackets had this depth and sit over the screw on the lamp (Robert, Dec 14).",
          m4, p("headH"), lapUnder));
        log.AppendLine(String.Format("  leg at the reliefs: {0:F1} thick over the middle {1:F0} of its {2:F0} width, {3:F1} under each pocket: {4:F0} N sideways at the frame -> {5:F0} MPa there",
          tl, bw - 2 * rl, bw, tr, p("knockN"), sgN));
        if (m1 < f6 + 1 || m2 < 1.5 || m3 < 1.5) log.AppendLine("  !! screw head relief is too tight");
        if (tr < 2.5) log.AppendLine("  !! under 2.5 mm of leg left over the screw head relief");
        if (bw - 2 * rl < 8) log.AppendLine("  !! under 8 mm of full-thickness leg between the two reliefs");
        if (sgN > 35) log.AppendLine("  !! over 35 MPa at the reliefs at the knock load");
      }
      if (p("relZfar") > sf - 2) log.AppendLine("  !! relief runs into the bend"); }
    // The lens frame of the fixture laps back over the side flat and over the end, stripT proud (test print, Nov 24:
    // the leg sat on the lap and held the pad off the angled face). Step the inside of the leg clear of it.
    double stX = p("stripT") + p("stripClr"), stZ = -(p("stripW") + p("stripBack")), endRelY = p("stripT") + p("endHeadH") + p("endRelClr");
    if (!footMode) PY(Rect(-1, stZ, stX, zJ + stX), y1 - 1, y2 + 1, true, "lens frame relief, side");
    log.AppendLine(String.Format("  lens frame lap: {0:F1} proud, taken as {1:F0} wide; leg stepped to x {2:F1} from z {3:F0} forward ({4:F1} clear); leg {5:F1} thick there",
      p("stripT"), p("stripW"), stX, stZ, p("stripClr"), xo - stX));
    // M6 slot through the pad, long axis down the slope, and a relief for the flange of the insert
    double hs = p("m6Slot") / 2, r = p("m6Clr") / 2;
    RevCutY(a.yi, a.cX - 1.0 * a.nX, a.cZ - 1.0 * a.nZ, a.nX, a.nZ, 1.0 + p("flangeRelDepth"), p("flangeRelD") / 2, "insert flange relief");
    RevCutY(a.yi, a.cX + hs * a.dX - a.nX, a.cZ + hs * a.dZ - a.nZ, a.nX, a.nZ, tp + 2, r, "M6 slot end 1");
    RevCutY(a.yi, a.cX - hs * a.dX - a.nX, a.cZ - hs * a.dZ - a.nZ, a.nX, a.nZ, tp + 2, r, "M6 slot end 2");
    PY(new double[][] {
      new double[] { a.cX - hs * a.dX - a.nX, a.cZ - hs * a.dZ - a.nZ }, new double[] { a.cX + hs * a.dX - a.nX, a.cZ + hs * a.dZ - a.nZ },
      new double[] { a.cX + hs * a.dX + (tp + 1) * a.nX, a.cZ + hs * a.dZ + (tp + 1) * a.nZ }, new double[] { a.cX - hs * a.dX + (tp + 1) * a.nX, a.cZ - hs * a.dZ + (tp + 1) * a.nZ } },
      a.yi - r, a.yi + r, true, "M6 slot middle");
    // The two M3 holes. FOOT: round, because the feet carry the frame and set where it sits along the lamp. TOP BRACKET: slots
    // along the length of the lamp, +/- brkScrewSlot, because the top is where the length errors of lamp and frame come out
    // (Dec 14 2026: the frame came 1 long on a lamp length known to a sixteenth. The cocked top brackets of that day were
    // the two hands swapped, not the float; the slots are there for the stack, which +/-1.9 did not cover on paper).
    double sp = p("brkScrewSpan") / 2, ss = footMode ? 0 : p("brkScrewSlot"), sd = p("screwClrD");
    if (ss > 0) {
      // the two ends of one slot overlap, so they cannot share a sketch: near ends in one cut, far ends in another
      CX(new double[][] { new double[] { a.yi - sp - ss, a.zScrew, sd }, new double[] { a.yi + sp - ss, a.zScrew, sd } }, a.jog - 1, a.jog + t + 1, true, "screw slot ends 1");
      CX(new double[][] { new double[] { a.yi - sp + ss, a.zScrew, sd }, new double[] { a.yi + sp + ss, a.zScrew, sd } }, a.jog - 1, a.jog + t + 1, true, "screw slot ends 2");
      PX(Rect(a.yi - sp - ss, a.zScrew - sd / 2, a.yi - sp + ss, a.zScrew + sd / 2), a.jog - 1, a.jog + t + 1, true, "screw slot 1");
      PX(Rect(a.yi + sp - ss, a.zScrew - sd / 2, a.yi + sp + ss, a.zScrew + sd / 2), a.jog - 1, a.jog + t + 1, true, "screw slot 2");
    } else CX(new double[][] { new double[] { a.yi - sp, a.zScrew, sd }, new double[] { a.yi + sp, a.zScrew, sd } },
      a.jog - 1, a.jog + t + 1, true, "screw holes");
    log.AppendLine(String.Format("  bracket: leg {0:F1} thick, air span front of lamp to block {1:F1}, pad {2:F1} long on a {3:F1} face, {4:F1} of pad beyond the slot",
      t, a.zb, lp, p("lightSlopeLen"), lp - p("insUpSlope") - hs - r));
    { double f6 = (p("m6Clr") - 6.0) / 2, f3 = (sd - 3.0) / 2, fy = f6 + f3 + ss;
      log.AppendLine(String.Format("  float along the length of the lamp: +/-{0:F1} = M6 in a {1:F1} wide slot ({2:F1}) + M3 in {3:F1} holes ({4:F1}){5}; along the slope +/-{6:F1}; needs a washer of {7:F0} OD or more under the M6",
        fy, p("m6Clr"), f6, sd, f3, ss > 0 ? String.Format(" + M3 slots ({0:F1}; {1:F1} wide x {2:F1} long, {3:F1} of leg beyond each end)", ss, sd, sd + 2 * ss, bw / 2 - sp - ss - sd / 2) : "", (p("m6Slot") + p("m6Clr") - 6.0) / 2, p("m6Clr") + 7));
      // what that float has to cover: lamp length by tape, insert position at each end, frame cut and seating, prints
      log.AppendLine(String.Format("  length stack it must cover: lamp length by tape 1.0, insert from each end 0.5 + 0.5, frame cut and seating 1.5 + 0.5, prints 0.5 -> {0:F1} worst case, {1:F1} root sum square",
        1.0 + 0.5 + 0.5 + 1.5 + 0.5 + 0.5, Math.Sqrt(1.0 + 0.25 + 0.25 + 2.25 + 0.25 + 0.25)));
      if (p("flangeRelD") < p("insFlangeD") + 2 * ((p("m6Clr") - 6.0) / 2) + 0.5) log.AppendLine("  !! flange relief too small for the float along the length"); }
    if (lp > p("lightSlopeLen") - 1) log.AppendLine("  !! pad runs past the angled face");
    if (lp - p("insUpSlope") - hs - r < 3) log.AppendLine("  !! under 3 mm of pad beyond the M6 slot");
    if (bw / 2 - sp - ss - sd / 2 < (ss > 0 ? 1.5 : 2.5)) log.AppendLine("  !! bracket screws under " + (ss > 0 ? "1.5" : "2.5") + " mm from the edge");
    if (footMode) {
      double wall = (a.yi - sp - sd / 2) - y1, flat = wall - p("soleTopR"), headD = 5.5;
      log.AppendLine(String.Format("  upper M3 hole: {0:F1} of leg between the hole and the edge ({1:F1} until Dec 15), {2:F1} of it flat inside the {3:F1} round; a {4:F1} screw head has {5:F1} of flat beyond it, a 7 washer {6:F1}",
        wall, wall - p("footLegUp"), flat, p("soleTopR"), headD, flat - (headD - sd) / 2, flat - (7.0 - sd) / 2));
      if (flat < 2.5) log.AppendLine("  !! under 2.5 mm of flat between the upper M3 hole and the round on the edge");
    }
    if (footMode && p("relDepth") > t - 2.5) log.AppendLine("  !! under 2.5 mm of leg left over the screw head relief");
    // bending check on the leg: a sideways knock F on the frame corner, taken across the air span
    double F = p("knockN"), arm = a.zScrew, I = bw * t * t * t / 12, sig = F * arm * (t / 2) / I, defl = F * arm * arm * arm / (3 * p("petgcfE") * I);
    log.AppendLine(String.Format("  leg bending: {0:F0} N sideways at the frame, arm {1:F1} mm -> {2:F1} MPa, {3:F2} mm deflection (E {4:F0} MPa assumed)", F, arm, sig, defl, p("petgcfE")));
    if (footMode) {
      // FOOT: the bracket for a bottom corner, carried on past the end of the housing (+y) to a sole on the table.
      // Prints sole down. The underside is the table plane Yb(z): a wedge, so the lamp leans back leanDeg.
      double fc = p("footClr"), yTop = p("footEndClr"), yBot = Yb(a.zTop + p("footFwd")) + 2, yThin = a.bumpY + p("footBlockClr");
      double zRear = -(p("lightH") + p("footBack")), zStep = a.zRearOut - 0.8, zFwd = a.zTop + p("footFwd");
      double xIn = ex - 0.1, zLegTop = zJ + sc;
      // Dec 14 2026, from the lamp in use: the sole is RELIEVED in the middle, so it stands on a pad at each end, and the
      // tail has a rail along each edge. The names: relief depth, the two ends of the relief, rail height at the tail end
      // and at the front of the inner rib, rib width, where the 45 deg lead-in ends, where the inner rib levels off.
      double solRel = p("soleRelief"), zPadR = zRear + p("solePadRear"), zPadF = zFwd - p("solePadFront");
      // Dec 15 2026 (Robert, from the slicer preview). The tail end LEANS IN by the lean of the lamp, the mirror of the toe:
      // drawn square to the lamp it leaned out by that much on the table, which was nobody's intention. Its foot stays at
      // zRear, so the stance is the same. The rails rise from the sole top on a plain 45 deg ramp starting at zRamp, just
      // past the corner radius: no step (the step was square to the lamp too, so it overhung on the bed).
      double tailA = 2 * p("leanDeg") * Math.PI / 180, tailIn = (Yb(zRear) - yTop) * Math.Tan(tailA), zRamp = zRear + tailIn + p("footCornerR") / Math.Cos(tailA) + 0.5;
      double ribE = p("ribEndH"), ribF = p("ribFrontH"), ribW = p("ribW"), ribLead = zRamp + ribE, ribK = ez + tp * a.nZ - 1.5;
      // leg and pad carried down to the sole, standing fc off the housing (end-cap laps, screw heads)
      double fs = (fc + 0.3 - fc * a.nX) / a.dX, fz = -sf + fc * a.nZ + fs * a.dZ;
      PY(new double[][] { new double[] { fc + 0.3, fz }, new double[] { fc + 0.3, zLegTop }, new double[] { xo, zLegTop }, new double[] { xo, zO2 },
        new double[] { ex + tp * a.nX, ez + tp * a.nZ }, new double[] { ex + fc * a.nX, ez + fc * a.nZ } }, y2 - 0.5, yTop + 0.5, false, "foot leg");
      PY(Rect(xIn, zRear, xo, zStep), yTop, yBot, false, "sole under the housing");
      PY(Rect(xIn, zStep - 0.5, xo, zFwd), yThin, yBot, false, "sole under the block");
      { double tc = Math.Cos(tailA), ts = Math.Sin(tailA), yb = Yb(zRear);     // up the tail end face: (y, z) = (-tc, ts)
        PX(new double[][] { new double[] { yb + 4 * tc, zRear - 4 * ts }, new double[] { yb - 14 * tc, zRear + 14 * ts }, new double[] { yb - 14 * tc, zRear - 6 }, new double[] { yb + 4 * tc, zRear - 6 } },
          xIn - 1, xo + 1, true, "tail end, leaning in"); }
      // ---- from the first test print of the foot (Nov 24)
      // The M6 is on the angled face, so its axis lies in the plane of the housing end. Nothing but friction stopped
      // the foot swivelling about it, and the housing end did not touch the sole at all (it stood on one screw head).
      // TAB: the sole carried in under the housing end, toward the centre line of the lamp, across the M6 axis.
      double xT = xIn - p("footTabIn"), zT1 = -p("footTabZ1"), zT2 = -p("footTabZ2");
      PY(Rect(xT, zT1, xIn + 1, zT2), yTop, yBot, false, "sole tab under the housing");
      // LANDS: two raised pads that touch the END of the housing (y = 0), one each side of the M6 axis. Whichever way
      // the foot tries to swivel, one of them is driven into the end of the housing. They also carry the weight,
      // straight down through the sole, and set the foot's height: push up until both touch, then tighten.
      double[][] lands = new double[][] { new double[] { p("landAx0"), p("landAz0"), p("landAx1"), p("landAz1") }, new double[] { p("landBx0"), p("landBz0"), p("landBx1"), p("landBz1") } };
      PY(Rect(lands[0][0], lands[0][1], lands[0][2], lands[0][3]), 0, yTop + 0.5, false, "land A");
      PY(Rect(lands[1][0], lands[1][1], lands[1][2], lands[1][3]), 0, yTop + 0.5, false, "land B");
      // RELIEFS for the lens frame lap, on the side and on the end, and for the screw through it at the corner of the end
      PY(Rect(-1, stZ, stX, zJ + stX), y1 - 1, endRelY, true, "lens frame relief, side");
      PY(Rect(xIn - 1, stZ, stX, zStep + 0.5), yTop - 1, endRelY, true, "lens frame and corner screw relief, end");
      { double[] lev = new double[2];
        for (int i = 0; i < 2; i++) {
          double lx = (lands[i][0] + lands[i][2]) / 2, lz = (lands[i][1] + lands[i][3]) / 2;
          lev[i] = -a.nZ * (lx - a.cX) + a.nX * (lz - a.cZ);
          foreach (double cx in new double[] { lands[i][0], lands[i][2] }) foreach (double cz in new double[] { lands[i][1], lands[i][3] }) {
            double edge = cz < -sf ? (cz + sf) * a.dX / a.dZ : 0;
            if (cx > edge - 2 || cz < -p("lightWingDepth") + 2 || cz > stZ - 1) log.AppendLine(String.Format("  !! land {0} corner at x {1:F0}, z {2:F0} is off the flat of the housing end", i == 0 ? "A" : "B", cx, cz));
          }
          if (i == 1 && (lands[i][0] < xT + 3 || lands[i][1] < zT1 + 3 || lands[i][3] > zT2 - 3)) log.AppendLine("  !! land B is at the edge of the tab");
        }
        log.AppendLine(String.Format("  anti-swivel: land A bears on the housing end {0:F0} mm one side of the M6 axis, land B {1:F0} mm the other side; tab reaches x {2:F0}, z {3:F0}..{4:F0}",
          lev[0], -lev[1], xT, zT1, zT2));
        if (lev[0] * lev[1] > 0 || Math.Abs(lev[0]) < 10 || Math.Abs(lev[1]) < 10) log.AppendLine("  !! lands do not straddle the M6 axis by 10 mm each");
        log.AppendLine(String.Format("  end relief: sole top dropped to {0:F1} below the housing end from z {1:F0} forward; the corner screw head stands {2:F1} proud there (lap {3:F1} + head {4:F1})",
          endRelY, stZ, p("stripT") + p("endHeadH"), p("stripT"), p("endHeadH"))); }
      // toe: the sole simply runs on footFwd in front of the cap at the same level; its front top edge is rounded off below
      // The part of the leg that sits in the block seat is carried straight down to the toe, outside the bumper face of the
      // block. Until Dec 15 2026 a 45 deg gusset stood under it, which left an acute undercut against the toe (Robert:
      // "extend this plate forward to fill in the gap"). Nothing lives in that gap: the cap ends at its bumper face.
      double gx = a.bumpX + 0.4;
      PX(Rect(y2 - 0.5, zLegTop - 0.5, yThin + 0.5, a.zLeg), gx, xo, false, "leg carried down to the toe");
      // diagonal brace: a web outside the side plane of the housing, from the top of the bracket down to the tail of the sole.
      // With bumpers at the two ends of the sole the lamp's weight lands between them; this makes that span a deep beam (creep).
      double zW = zO2 + 1, bx0 = fc + 0.3, rT = p("footCornerR");
      // The M6 is driven from outside along the normal to the angled face. That line crosses the brace; the brace is
      // held below a tool cylinder of radius toolR about it (it drops steeply behind the leg, then runs shallow to the tail).
      double tR = p("toolR"), s0 = (bx0 - a.cX) / a.nX, zLos = a.cZ + s0 * a.nZ, zC = zLos + tR / Math.Abs(a.nX), yCut = a.yi + tR;
      if (zC > zW - 10) { zC = zW - 10; log.AppendLine("  !! brace cannot clear the M6 tool line"); }
      // Dec 14 2026: at the tail the brace used to run out to footBraceEnd (3). It now stands ribEndH there, reached by a
      // 45 deg ramp from the sole top, to match the inner rib: the two make the tail a channel. Still under the tool line.
      PX(new double[][] { new double[] { yTop + 0.5, zRamp }, new double[] { yTop, zRamp }, new double[] { yTop - ribE, ribLead }, new double[] { yCut, zC },
        new double[] { y1, zW - 6 }, new double[] { y1, zW }, new double[] { yTop + 0.5, zW } },
        bx0, xo, false, "side brace");
      // INNER RIB (his son's idea, Dec 14): a second rail along the tail, at the edge toward the middle of the lamp, opposite
      // the brace. The M6 is driven from the other side, so no tool line limits it; the fender washer under the M6 does.
      // Dec 15: it is built here, before any rounding, flush with the edge of the sole, and it runs INTO the pad on the
      // angled face. Its front is the plane the foot leg already stands on, footClr off the angled face of the housing, so
      // the end of the pad is buried in it up to the height of the rib. (It used to stop square 1.4 short: a slit.)
      double soX = ex + fc * a.nX, soZ = ez + fc * a.nZ, soK = a.dZ / a.dX, zSoIn = soZ + (xIn - soX) * soK, zSoOut = soZ + (xIn + ribW - soX) * soK;
      PX(new double[][] { new double[] { yTop + 0.5, zRamp }, new double[] { yTop, zRamp }, new double[] { yTop - ribE, ribLead }, new double[] { yTop - ribF, ribK },
        new double[] { yTop - ribF, zSoIn }, new double[] { yTop + 0.5, zSoIn } }, xIn, xIn + ribW, false, "inner rib");
      PY(new double[][] { new double[] { xIn, zSoIn - 0.5 }, new double[] { xIn + ribW, zSoIn - 0.5 }, new double[] { xIn + ribW, zSoOut }, new double[] { xIn, zSoIn } },
        yTop - ribF, yTop + 0.5, false, "inner rib root");
      if (ribK > zSoIn - 2) log.AppendLine("  !! the inner rib reaches full height less than 2 mm from its front");
      if (yTop - ribE < yCut + 1) log.AppendLine("  !! the brace at the tail is as high as the M6 tool line allows");
      { double wt = xo - bx0, zh = -p("lightWingDepth"), hh = (Yb(zh) - yCut) + (y1 < yCut && zh > zC ? (yCut - y1) * (zh - zC) / (zW - 6 - zC) : 0);   // depth of web + sole where the housing ends
        // Balance: the fixture alone balances cgInset in front of the wing back (Robert, on a straightedge). The frame and
        // diffuser pull the centre of gravity of the whole lamp forward. Bumpers sit bumpIn from each end of the sole.
        double bi = p("bumpIn"), wFix = p("lampWeightN") - p("frameWeightN"), zFix = -(p("lightWingDepth") - p("cgInset")), zFrm = (a.zRearOut + a.zFront) / 2;
        double zcg = (wFix * zFix + p("frameWeightN") * zFrm) / p("lampWeightN"), ycg = -p("lightL") / 2, th = p("leanDeg") * Math.PI / 180, cth = Math.Cos(th), sth = Math.Sin(th);
        double zBf = zFwd - bi, zBr = zRear + bi, yBf = Yb(zBf) + p("bumpH"), yBr = Yb(zBr) + p("bumpH");
        // along the table (t) and up from it (u), in the lamp's z, y: t = (cos, sin), u = (sin, -cos)
        double dR = (zcg - zBr) * cth + (ycg - yBr) * sth, hR = (zcg - zBr) * sth - (ycg - yBr) * cth;
        double dF = -((zcg - zBf) * cth + (ycg - yBf) * sth), hF = (zcg - zBf) * sth - (ycg - yBf) * cth;
        log.AppendLine(String.Format("  balance: fixture at z {0:F0}, frame at z {1:F0} -> whole lamp at z {2:F0}; centre {3:F0} above the table (taken at mid-length); lamp leans back {4:F1} deg", zFix, zFrm, zcg, hR, p("leanDeg")));
        log.AppendLine(String.Format("  tips BACKWARD after a further {0:F1} deg ({1:F0} mm of stance behind the centre), FORWARD after {2:F1} deg ({3:F0} mm in front)",
          Math.Atan2(dR, hR) * 180 / Math.PI, dR, Math.Atan2(dF, hF) * 180 / Math.PI, dF));
        { double v1b = Math.Atan2(zcg + p("lightH"), p("lightL") / 2) * 180 / Math.PI, v1f = Math.Atan2(a.zFront - zcg, p("lightL") / 2) * 180 / Math.PI, v1l = p("v1LeanDeg");
          log.AppendLine(String.Format("  for comparison, v1 stands on its frame front and the back of the driver channel, leaning back {0:F1} deg: {1:F1} deg backward, {2:F1} deg forward", v1l, v1b - v1l, v1f + v1l)); }
        double span = dR + dF, la = dF, lb = dR, W = p("lampWeightN") / 2;
        { double Rf = W * lb / span, toeArm = Math.Max(0, zBf - a.zTop), Zt = (xo - xIn) * Math.Pow(Yb(a.zTop) - yThin, 2) / 6;
          log.AppendLine(String.Format("  toe: front bumper carries {0:F0} N, {1:F0} mm in front of the block -> {2:F2} MPa sustained at the root ({3:F1} deep there)", Rf, toeArm, Rf * toeArm / Zt, Yb(a.zTop) - yThin)); }
        // Section where the housing ends (the brace is at its shallowest under load there): sole as flange, brace as web.
        double Mb = W * la * lb / span, Mh = W * la / span * (zh - zBr);
        hh -= solRel;
        double tf = Yb(zh) - yTop - solRel, bf = xo - xIn, hw = hh - tf, Af = bf * tf, Aw = wt * hw, yc = (Af * tf / 2 + Aw * (tf + hw / 2)) / (Af + Aw);
        double It = bf * tf * tf * tf / 12 + Af * (yc - tf / 2) * (yc - tf / 2) + wt * hw * hw * hw / 12 + Aw * (tf + hw / 2 - yc) * (tf + hw / 2 - yc);
        double sg = Mh * Math.Max(yc, hh - yc) / It, sg0 = Mb * (tf / 2) / (bf * tf * tf * tf / 12);
        log.AppendLine(String.Format("  foot span between bumpers {0:F0}; {1:F0} N per foot landing {2:F0} from the front one -> {3:F0} N.mm at the load, {4:F0} where the housing ends", span, W, la, Mb, Mh));
        log.AppendLine(String.Format("  foot sustained bending where the housing ends: sole + brace {0:F0} deep -> {1:F2} MPa (sole alone, at the load, would be {2:F1} MPa)", hh, sg, sg0));
        // The tail is a cantilever from where the housing ends back to the rear bumper, and both the wedge and the brace
        // thin out along it: find the worst section rather than trust the one at the housing.
        // The same scan gives the spring of the tail: deflection at the rear pad per newton there, summed section by section.
        // Beside it, the foot as it was until Dec 14 (flat sole, one brace running out to footBraceEnd), for comparison.
        double worst = 0, zWorst = 0, Rr = W * la / span, tipC = 0, tipC0 = 0, be = p("footBraceEnd");
        for (double zz = zBr + 2; zz <= zh; zz += 2) {
          double steep = yCut + (y1 - yCut) * Math.Min(1, (zz - zC) / (zW - 6 - zC));
          double top = zz >= zC ? steep : (zz < zRamp ? yTop : (zz < ribLead ? yTop - (zz - zRamp) : (yTop - ribE) + (yCut - (yTop - ribE)) * (zz - ribLead) / (zC - ribLead)));
          double top0 = zz >= zC ? steep : (zz < zRear + rT ? yTop : (yTop - be) + (yCut - (yTop - be)) * (zz - zRear - rT) / (zC - zRear - rT));
          double f1 = Yb(zz) - yTop - (zz > zPadR && zz < zPadF ? solRel : 0), w1 = Math.Max(0, yTop - top);
          double w2 = zz < zRamp ? 0 : (zz < ribLead ? zz - zRamp : (zz < ribK ? ribE + (ribF - ribE) * (zz - ribLead) / (ribK - ribLead) : ribF));
          double[] q1 = SectI(new double[] { bf, 0, f1 }, new double[] { wt, f1, f1 + w1 }, new double[] { ribW, f1, f1 + w2 });
          double f0 = Yb(zz) - yTop - solRel;      // the old sole: no pads under it
          double[] q0 = SectI(new double[] { bf, 0, f0 }, new double[] { wt, f0, f0 + Math.Max(0, yTop - top0) });
          double s1 = Rr * (zz - zBr) * q1[1] / q1[0];
          if (s1 > worst) { worst = s1; zWorst = zz; }
          tipC += (zz - zBr) * (zz - zBr) / (p("petgE") * q1[0]) * 2; tipC0 += (zz - zBr) * (zz - zBr) / (p("petgE") * q0[0]) * 2;
        }
        double tipE = Rr * tipC, push = p("lightL") / (2 * (zFwd - zRear));
        log.AppendLine(String.Format("  tail spring (solid section, E {0:F0}): {1:F1} um per N at the rear pad; the Dec 14 foot, flat sole and one brace, {2:F1}: {3:F2} times as stiff",
          p("petgE"), 1000 * tipC, 1000 * tipC0, tipC0 / tipC));
        log.AppendLine(String.Format("  tail spring: a push of 10 N at the top of the lamp puts about {0:F0} N on each rear pad -> {1:F2} mm there, {2:F1} mm at the top (was {3:F1}); the tail is one spring of several",
          10 * push, 10 * push * tipC, 10 * push * tipC * p("lightL") / (zFwd - zRear), 10 * push * tipC0 * p("lightL") / (zFwd - zRear)));
        log.AppendLine(String.Format("  creep: rear bumper carries {0:F1} N, front {1:F1} N per foot; worst sustained stress along the tail {2:F2} MPa at z {3:F0}", Rr, W - Rr, worst, zWorst));
        log.AppendLine(String.Format("  creep: tail deflects about {0:F2} mm at the bumper when new (E {1:F0}); three times that over years would add {2:F2} deg of lean", tipE, p("petgE"), Math.Atan2(3 * tipE, span) * 180 / Math.PI));
        if (worst > 1.0) log.AppendLine("  !! sustained stress over 1 MPa: creep"); }
      log.AppendLine(String.Format("  M6 line of sight: tool axis crosses the brace at z {0:F0}; brace top held {1:F0} below the axis from z {2:F0} back to the tail", zLos, tR, zC));
      // everything below the table plane comes off: this face is the bed face of the print
      PX(new double[][] { new double[] { Yb(zRear - 5), zRear - 5 }, new double[] { Yb(zFwd + 5), zFwd + 5 }, new double[] { yBot + 5, zFwd + 5 }, new double[] { yBot + 5, zRear - 5 } },
        xT - 5, xo + 5, true, "table plane");
      // the side screw-head relief carried through to the end
      PX(Rect(y2 - p("relLen"), -p("relZfar"), yTop - 0.2, -p("relZnear")), -1, sc + p("relDepth"), true, "screw head relief to the end");
      double thin = Yb(zStep) - yThin - (zStep > zPadR && zStep < zPadF ? solRel : 0), wS = xo - xIn;
      log.AppendLine(String.Format("  foot: sole {0:F1} wide, z {1:F1}..{2:F1} ({3:F0} long); a wedge {4:F1} thick at the tail (pad included), {5:F1} under the front of the housing (over the relief), {6:F1} at the toe root (pad included)",
        wS, zRear, zFwd, zFwd - zRear, Yb(zRear) - yTop, Yb(0) - yTop - solRel, Yb(a.zTop) - yThin));
      log.AppendLine(String.Format("  foot: housing end sits {0:F1} above the sole (end screw heads {1:F1}), cap {2:F1} above it; the housing end is {3:F1} off the table at its back edge and {4:F1} at its front",
        yTop, p("endHeadH"), p("footBlockClr"), Yb(-p("lightH")), Yb(0)));
      log.AppendLine(String.Format("  foot: stance front to back {0:F0} mm, {1:F0} behind the housing back, {2:F0} in front of the frame", zFwd - zRear, p("footBack"), p("footFwd")));
      if (yTop < p("endHeadH") + 0.5) log.AppendLine("  !! sole under 0.5 clear of the end screw heads");
      if (thin < 2.5) log.AppendLine("  !! sole under the block is under 2.5 thick");
    }
    // ---- corners. Edges that stand vertical in the print get radii. Corners that touch the bed get 45 deg chamfers
    // (a round tangent to the bed is an overhang). Bracket prints on either flat face (y1 or y2); the foot prints on its sole.
    {
      double rv = p("visR"), re = p("edgeR"), xm = (a.jog + xo) / 2, ym = (y1 + y2) / 2;
      double pmx = ex + tp / 2 * a.nX, pmz = ez + tp / 2 * a.nZ;
      if (footMode) {
        Fil(rv, "leg top corner", V(xm, y1, a.zLeg));
        Fil(rv, "pad end corner", V(pmx, y1, pmz));
      } else {
        ChamE(rv, "leg top corners", V(xm, y1, a.zLeg), V(xm, y2, a.zLeg));
        ChamE(rv, "pad end corners", V(pmx, y1, pmz), V(pmx, y2, pmz));
        Fil(p("bendOutR"), "outside of the bend", V(xo, ym, zO2));
      }
      if (!footMode) Fil(rv * 0.75, "leg top outer edge", V(xo, ym, a.zLeg));
      Fil(rv * 0.75, "pad end outer edge", V(ex + tp * a.nX, ym, ez + tp * a.nZ));
      Fil(re, "leg top inner edge", V(a.jog, ym, a.zLeg));
      Fil(re, "pad end inner edge", V(ex, ym, ez));
      if (footMode) {
        double fc = p("footClr"), yTop = p("footEndClr"), yThin = a.bumpY + p("footBlockClr");
        double zRear = -(p("lightH") + p("footBack")), zFwd = a.zTop + p("footFwd"), xIn = ex - 0.1, bx0 = fc + 0.3;
        double fs = (fc + 0.3 - fc * a.nX) / a.dX, fz = -sf + fc * a.nZ + fs * a.dZ, rT = p("footCornerR");
        double s0 = (bx0 - a.cX) / a.nX, zC = a.cZ + s0 * a.nZ + p("toolR") / Math.Abs(a.nX), yCut = a.yi + p("toolR"), zW = zO2 + 1;
        double tailA = 2 * p("leanDeg") * Math.PI / 180, tailIn = (Yb(zRear) - yTop) * Math.Tan(tailA), zRamp = zRear + tailIn + rT / Math.Cos(tailA) + 0.5;
        double solRel = p("soleRelief"), zPadR = zRear + p("solePadRear"), zPadF = zFwd - p("solePadFront");
        double ribE = p("ribEndH"), ribF = p("ribFrontH"), ribW = p("ribW"), ribLead = zRamp + ribE, ribK = ez + tp * a.nZ - 1.5, rs = p("soleTopR");
        double xT = xIn - p("footTabIn"), zT1 = -p("footTabZ1"), zT2 = -p("footTabZ2");
        double zOutR = ez + tp * a.nZ + (xIn + ribW - (ex + tp * a.nX)) * a.dZ / a.dX;                 // where the rib's side meets the outer face of the pad
        double zmB = (ribLead + zC) / 2, ymB = (yTop - ribE) + (yCut - (yTop - ribE)) * (zmB - ribLead) / (zC - ribLead);   // a point on the brace top, mid tail
        double zmR = (ribLead + ribK) / 2, ymR = (yTop - ribE) - (ribF - ribE) * (zmR - ribLead) / (ribK - ribLead);         // and on the rib top
        // 1. corners seen from above (edges that stand upright in the print)
        { double zTc = zRear + (Yb(zRear) - (yTop + 2)) * Math.Tan(tailA);      // the leaning tail end, at the height of the pick point
          Fil(rT, "sole tail corners", V(xo, yTop + 2, zTc), V(xIn, yTop + 2, zTc)); }
        Fil(p("footFrontR"), "sole front corners", V(xo, Yb(zFwd) - 3, zFwd), V(xIn, Yb(zFwd) - 3, zFwd));
        Fil(p("footTabR"), "tab corners", V(xT, yTop + 2, zT1), V(xT, yTop + 2, zT2));
        Fil(3, "tab roots", V(xIn, yTop + 2, zT1), V(xIn, yTop + 2, zT2));
        // 2. corners seen from the side: the outline of the brace and of the rib
        Fil(p("braceKinkR"), "brace kink", V((bx0 + xo) / 2, yCut, zC));
        Fil(rv, "brace top corner", V((bx0 + xo) / 2, y1, zW - 6));
        Fil(p("rampFootR"), "ramp foot, brace", V((bx0 + xo) / 2, yTop, zRamp));
        Fil(p("rampFootR"), "ramp foot, rib", V(xIn + ribW / 2, yTop, zRamp));
        Fil(p("rampTopR"), "ramp top, brace", V((bx0 + xo) / 2, yTop - ribE, ribLead));
        Fil(p("rampTopR"), "ramp top, rib", V(xIn + ribW / 2, yTop - ribE, ribLead));
        // 3. inside corners
        Fil(p("insideR"), "inside corner of the foot leg", V(fc + 0.3, (y2 + yTop) / 2, fz));
        Fil(p("insideR"), "brace to sole", V(bx0, yTop, zC - 20));
        Fil(p("insideR"), "inner rib to sole", V(xIn + ribW, yTop, zmR));
        // a small radius here: the fender washer under the M6 comes down past the top of the rib, and whatever this corner
        // takes along the face of the pad comes off the room the washer has before it rides up on something
        Fil(p("edgeR"), "inner rib to pad", V(xIn + ribW, yTop - ribF / 2, zOutR));
        // SEAT OF THE CAP (Robert, Dec 15: some fillet on the inner corners where the frame sits, for stress). The wall that
        // carries the frame rises from the toe, and its root lies in a layer of the print: a sideways knock on the frame
        // pulls that corner open across the layers. Rounds at the foot of the wall (inside, and round its front end), at its
        // root corner behind the cap, and at the step up from the toe: one feature, so the corners between them blend.
        // They go in BEFORE the edge radius, and run out flush at the two sides of the foot. The edge of the toe then joins
        // the front edge of the leg in one smooth line through the end of the round, so the toe takes the same radius as
        // everything else (it had toeNoseR, 5, of its own until now; a second radius cannot stop part way along that line).
        // The cap stands footBlockClr above the toe and 0.4 from the wall: a round of seatR passes under its edge. Logged.
        { double zStep = a.zRearOut - 0.8, zLegTop = zJ + sc, gx = a.bumpX + 0.4, sr = p("seatR");
          double[] e1 = V(gx, yThin, (zStep + a.zLeg) / 2), e2 = V((gx + xo) / 2, yThin, a.zLeg), e6 = V((xIn + gx) / 2, yThin, zStep);
          double[] e5 = V(gx, (y2 + yTop) / 2, zLegTop), e3 = V(gx, yTop, (zLegTop + zStep) / 2), e4 = V(gx, (yTop + yThin) / 2, zStep), e7 = V((stX + gx) / 2, yTop, zLegTop);
          // The leg's front inner edge already has a small round (edgeR) that runs down the front corner of this wall, so
          // the two edges at the foot of the wall are joined by a short arc: they have to be picked as a tangent chain.
          // (Found with TrySeq and EdgesNear, Dec 15: picked as two plain edges, SolidWorks refused at every radius.)
          { int mk = log.Length;
            Feature fSeat = FilC(sr, "seat of the cap, inside corners", e1, e2, e6, e5, e3, e4, e7);
            if (fSeat == null) {
              log.Length = mk;
              log.AppendLine("  cap seat: SolidWorks would not make the rounds as one feature; made as three");
              FilC(sr, "seat: foot of the wall", e1, e2);
              Fil(sr, "seat: wall root", e5, e3, e4, e7);
              Fil(sr, "seat: step to toe", e6);
            } }
          double dW = gx - a.bumpX, dS = a.zRearOut - zStep, hW = sr - Math.Sqrt(Math.Max(0, sr * sr - (sr - dW) * (sr - dW))), hS = sr - Math.Sqrt(Math.Max(0, sr * sr - (sr - dS) * (sr - dS)));
          log.AppendLine(String.Format("  cap seat: {0:F1} rounds at the foot of the wall and of the step; under the edge of the cap they stand {1:F1} and {2:F1} above the toe, and the cap is {3:F1} above it: {4:F1} clear",
            sr, hW, hS, p("footBlockClr"), p("footBlockClr") - Math.Max(hW, hS)));
          if (p("footBlockClr") - Math.Max(hW, hS) < 1.5) log.AppendLine("  !! under 1.5 mm between the cap and the rounds in its seat"); }
        // 4. ONE radius, soleTopR, on every top edge (Robert, Dec 15: match the fillet the sole already had). It runs as one
        // chain from the tail up both ramps: along the brace and the top of the outer face, round the top of the leg and
        // down its front to the toe on one side; along the rib to the pad on the other. Then the inner edges of the two
        // rails, and the edge of the tab and of the sole under the housing.
        FilC(rs, "top edge: tail, rails, outer face", V((xIn + xo) / 2, yTop, zRear + tailIn), V(xo, ymB, zmB), V(xIn, ymR, zmR),
          V(xo, y1, (zW + a.zLeg) / 2), V(xo, (y1 + yThin) / 2, a.zLeg), V((xIn + xo) / 2, yThin, zFwd));
        FilC(rs, "top edge: rails, inner", V(bx0, ymB, zmB), V(xIn + ribW, ymR, zmR));
        FilC(rs, "top edge: tab and sole", V(xT, yTop, (zT1 + zT2) / 2));
        Cham(p("bedCham"), "bed face chamfer", V(xIn + 15, Yb(zRear + 40), zRear + 40));
        { double wR = p("fenderD") / 2, dy = (yTop - ribF) - a.yi;    // top of the rib below the M6 axis (y runs down)
          if (dy >= wR) log.AppendLine(String.Format("  inner rib: its top is {0:F1} below the bottom of a {1:F0} washer", dy - wR, 2 * wR));
          else {
            double xw = a.cX + tp * a.nX + Math.Sqrt(wR * wR - dy * dy) * a.dX, gapX = xw - (xIn + ribW);
            double filS = p("edgeR") / Math.Tan(Math.Acos(a.dZ) / 2), room = gapX / Math.Abs(a.dX) - filS;     // the corner radius, along the face of the pad
            log.AppendLine(String.Format("  inner rib: a {0:F0} washer under the M6 hangs {1:F1} below the top of the rib and clears it sideways by {2:F1}; the foot would have to sit {3:F1} up the slope from nominal for the washer to reach the radius in the corner ({4:F1} along the pad)",
              2 * wR, wR - dy, gapX, room, filS));
            if (room < 2.5) log.AppendLine("  !! the inner rib is within 2.5 mm of the washer");
          }
          double zSoIn = ez + fc * a.nZ + (xIn - (ex + fc * a.nX)) * a.dZ / a.dX, wcx = p("lightSlopeLen") * a.dX, wcz = -p("lightWingDepth");
          log.AppendLine(String.Format("  inner rib: {0:F1} wide, flush with the edge of the sole; a 45 deg ramp from the sole top at z {1:F0} to {2:F0} high at z {3:F0}, {4:F0} high from z {5:F0}; it runs into the pad, its front {6:F1} off the angled face of the housing like the foot leg, and its corner {7:F1} from the corner of the wing",
            ribW, zRamp, ribE, ribLead, ribF, ribK, fc, Math.Sqrt((xIn - wcx) * (xIn - wcx) + (zSoIn - wcz) * (zSoIn - wcz))));
          log.AppendLine(String.Format("  tail end leans in {0:F0} deg from square to the lamp ({1:F0} deg on the table, the mirror of the toe): {2:F1} in at the sole top; edge radius {3:F1} on all the top edges",
            tailA * 180 / Math.PI, p("leanDeg"), tailIn, rs));
          if (ribW > (xo - xIn) - (xo - bx0) - 12) log.AppendLine("  !! under 12 mm of floor between the rib and the brace"); }
        // RELIEF: the middle of the sole stands solRel off the table, so the foot stands on a pad at each end and nowhere
        // else (the Dec 14 foot printed 0.5 hollow-side-up and rocked on its middle). The pads are added material (see Yb):
        // this cut takes away only what Yb added between them. Ends at 45 deg, which print without support; the flat of
        // the relief needs it. Cut after the bed chamfer, which stays on the outside of the pads.
        { double lnA = p("leanDeg") * Math.PI / 180, lnC = Math.Cos(lnA), lnS = Math.Sin(lnA);     // along the table toward the front: (y, z) = (lnS, lnC); up from it: (-lnC, lnS)
          PX(new double[][] { new double[] { Yb(zPadR) + lnC, zPadR - lnS }, new double[] { Yb(zPadR), zPadR },
            new double[] { Yb(zPadR) + solRel * (lnS - lnC), zPadR + solRel * (lnC + lnS) }, new double[] { Yb(zPadF) + solRel * (-lnS - lnC), zPadF + solRel * (-lnC + lnS) },
            new double[] { Yb(zPadF), zPadF }, new double[] { Yb(zPadF) + lnC, zPadF - lnS } }, xIn - p("footTabIn") - 5, xo + 5, true, "sole relief");
          double thinR = Yb(zPadR) - yTop - solRel, thinF = Yb(zPadF) - yThin - solRel;
          log.AppendLine(String.Format("  sole relief: {0:F1} deep from z {1:F0} to z {2:F0} ({3:F0} long), 45 deg at each end; rear pad {4:F0} long, front pad {5:F0}; sole left over the relief {6:F1} at the rear pad, {7:F1} at the front one",
            solRel, zPadR, zPadF, zPadF - zPadR, p("solePadRear"), p("solePadFront"), thinR, thinF));
          if (thinR < 5 || thinF < 5) log.AppendLine("  !! under 5 mm of sole over the relief");
          if (zPadF < a.zRearOut || zPadR > -p("lightH")) log.AppendLine("  !! a pad reaches in under the load: the foot could rock on its inner edge"); }
        // L or R sunk into the underside of the sole, where it does not show: the side of the lamp the foot goes on AS YOU
        // FACE THE DIFFUSER. Hand A is the left foot. Cut last, so the bed chamfer does not run round the letter.
        // It sits in the REAR PAD, which is on the bed: over the relief it would be printed on support.
        SoleMark(sgn > 0 ? 'L' : 'R', (xIn + xo) / 2, -p("markZ"), p("markH"), p("markStroke"), p("markDepth"));
        log.AppendLine(String.Format("  mark: '{0}' under the sole ({1} foot as you face the diffuser), {2:F0} high, strokes {3:F1} wide and {4:F1} deep, centred {5:F0} behind the front of the lamp on a sole {6:F1} wide",
          sgn > 0 ? 'L' : 'R', sgn > 0 ? "left" : "right", p("markH"), p("markStroke"), p("markDepth"), p("markZ"), xo - xIn));
        if (xo - xIn < p("markH") + 6) log.AppendLine("  !! the mark is within 3 mm of the edge of the sole");
        if (-p("markZ") - p("markH") / 3 < zRear + 4 || -p("markZ") + p("markH") / 3 > zPadR - 3) log.AppendLine("  !! the mark is not inside the rear pad");
      } else {
        // Edges of the two flat faces, chained along tangents; the small relief arc at the inside of the bend is left as
        // it is. Both faces get the bed chamfer: the part is the same about its middle and either face can go on the bed.
        foreach (double yy in new double[] { y1, y2 })
          ChamC(p("bedChamSmall"), yy == y1 ? "edge chamfer, face 1" : "edge chamfer, face 2", V(xo, yy, 0), V(sc, yy, -22), V(stX, yy, -5), V(a.jog, yy, a.zLeg - 6),
            V(ex / 2 + tp * a.nX, yy, (ez - sf) / 2 + tp * a.nZ), V(ex / 2, yy, (ez - sf) / 2));
        // The screw head reliefs, one at each edge. Cut after the chamfers, which find their edges by points the pockets
        // remove. Round ends: the one on the bed prints as an arch.
        double rl = p("relLen"), ya = Math.Min(y2 - rl + nr, y2), yb = Math.Max(y1 + rl - nr, y1);
        CX(new double[][] { new double[] { ya, nz, 2 * nr } }, -1, rdx, true, "screw head relief 1, round end");
        PX(Rect(ya, -p("relZfar"), y2 + 1, -p("relZnear")), -1, rdx, true, "screw head relief 1");
        CX(new double[][] { new double[] { yb, nz, 2 * nr } }, -1, rdx, true, "screw head relief 2, round end");
        PX(Rect(y1 - 1, -p("relZfar"), yb, -p("relZnear")), -1, rdx, true, "screw head relief 2");
        double left = Math.Sqrt((xo - sc) * (xo - sc) + (zO2 + sf) * (zO2 + sf)) - p("cornerRelBack") - p("cornerRelR") - 0.147 * p("bendOutR");
        log.AppendLine(String.Format("  plastic across the bend after the outside radius: about {0:F1}", left));
        if (left < 5.5) log.AppendLine("  !! under 5.5 mm of plastic across the bend");
      }
    }
    Finish(path, tag, 0.15, 0.2, 0.35, imgDir, "*Isometric", 7);
  }

  // ---------------------------------------------------------------- mock of one corner: housing, diffuser, channel stubs (hand A)
  static void BuildMock(string path, string imgDir) {
    if (!OpenOrNew(path)) return;
    Lay a = L(); sgn = 1;
    double far = -p("mockExtent"), sf = p("lightSideFlat"), wd = p("lightWingDepth");
    double bx = p("lightSlopeLen") * a.dX;
    PY(new double[][] { new double[] { 0, 0 }, new double[] { 0, -sf }, new double[] { bx, -wd }, new double[] { far, -wd }, new double[] { far, 0 } }, far, 0, false, "housing");
    PZ(Rect(far, far, a.webInX - p("edgeW"), a.webInY - p("edgeL")), p("gap"), a.zf, false, "diffuser");
    PY(new double[][] {
      new double[] { a.tipX, a.zRearOut }, new double[] { a.webOutX, a.zRearOut }, new double[] { a.webOutX, a.zFront }, new double[] { a.tipX, a.zFront },
      new double[] { a.tipX, a.zf }, new double[] { a.webInX, a.zf }, new double[] { a.webInX, a.zRearIn }, new double[] { a.tipX, a.zRearIn } },
      far, a.ys, false, "side channel");
    PX(new double[][] {
      new double[] { a.tipY, a.zRearOut }, new double[] { a.webOutY, a.zRearOut }, new double[] { a.webOutY, a.zFront }, new double[] { a.tipY, a.zFront },
      new double[] { a.tipY, a.zf }, new double[] { a.webInY, a.zf }, new double[] { a.webInY, a.zRearIn }, new double[] { a.tipY, a.zRearIn } },
      far, a.xe, false, "end channel");
    CX(new double[][] { new double[] { -p("headFromEnd"), -p("headBack"), p("headD") } }, -1, p("headH"), false, "side screw head");
    { double st = p("stripT"), sw2 = p("stripW");
      PY(Rect(far, -sw2, st, 0), far, st, false, "lens frame lap");
      List<double[]> ring = new List<double[]>();
      for (int i = 0; i < 20; i++) ring.Add(new double[] { -p("cornerScrewX") + p("cornerScrewD") / 2 * Math.Cos(i * Math.PI / 10), -p("cornerScrewZ") + p("cornerScrewD") / 2 * Math.Sin(i * Math.PI / 10) });
      PY(ring.ToArray(), -1, st + p("endHeadH"), false, "corner screw head on the end"); }
    RevCutYAdd(a.yi, a.cX - 1.0 * a.nX, a.cZ - 1.0 * a.nZ, a.nX, a.nZ, 1.0 + p("insFlangeH"), p("insFlangeD") / 2, "insert flange");
    Finish(path, "lb_mock_corner", 0.75, 0.75, 0.75, imgDir, "*Isometric", 7);
  }

  // ---------------------------------------------------------------- spacer: fills the slot behind the diffuser, mid-span
  // Same section as the tongues of the corner blocks. Epoxied to the channel (rear leg and web), NOT to the sheet:
  // a push on the front of the diffuser goes straight into the rear leg in compression, and no bond is asked to hold it.
  // Own frame: x along the channel, y into the slot from the web (y = 0), z through the thickness. Prints flat.
  static void BuildSpacer(string path, string imgDir) {
    if (!OpenOrNew(path)) return;
    Lay a = L(); sgn = 1;
    double th = a.zSeat - a.zb, d = p("chanSlotDepth") - p("spacerShort"), c = p("spacerCham"), len = p("spacerLen");
    PX(new double[][] { new double[] { 0, c }, new double[] { c, 0 }, new double[] { d, 0 }, new double[] { d, th }, new double[] { c, th }, new double[] { 0, th - c } }, 0, len, false, "spacer");
    double sideFree = p("diffL") + 2 * p("edgeL") + 2 * p("chanFloor") - 2 * p("armSide") - 2 * p("tongueLen"), endFree = p("diffW") + 2 * p("edgeW") + 2 * p("chanFloor") - 2 * p("armEnd") - 2 * p("tongueLen");
    int ns = (int)p("spacerPerSide"), ne = (int)p("spacerPerEnd");
    log.AppendLine(String.Format("  spacer: {0:F2} thick (same as the tongues), {1:F1} into a {2:F2} slot, {3:F0} long, {4:F1} chamfer on the web-side edges", th, d, p("chanSlotDepth"), len, c));
    log.AppendLine(String.Format("  side channel: {0:F0} between tongues, {1} spacers -> {2:F0} of unsupported sheet edge between supports", sideFree, ns, (sideFree - ns * len) / (ns + 1)));
    log.AppendLine(String.Format("  end channel: {0:F0} between tongues, {1} spacers -> {2:F0} between supports; {3} spacers in all", endFree, ne, (endFree - ne * len) / (ne + 1), 2 * ns + 2 * ne));
    Finish(path, "lb_spacer", 0.15, 0.2, 0.35, imgDir, "*Isometric", 7);
  }

  // ---------------------------------------------------------------- whole lamp, for looking at
  // Global frame: X across the width (0 at the centre), Y along the length (0 at the centre, +Y is the TOP end,
  // the feet are at -Y), Z toward the viewer (0 at the front edge of the housing). SolidWorks shows Y up.
  // The housing, diffuser and channels are stand-ins built from the same parameters; they are not print parts.
  static void BuildHousing(string path, string imgDir) {
    if (!OpenOrNew(path)) return;
    Lay a = L(); sgn = 1;
    double W2 = p("lightW") / 2, L2 = p("lightL") / 2, sf = p("lightSideFlat"), wd = p("lightWingDepth"), run = -p("lightSlopeLen") * a.dX, cw = p("sdChanW") / 2, H = p("lightH");
    // driver channel: body sdChanW wide (measured Nov 24), lid sdLidW wide with a skirt, top of the lid at z = -H. (lightChanW is the same width from the Nov 23 sketch: 3.32 in, first misread as 3.92. Not used; sdLidW is the caliper reading.)
    // Hanger hardware as one block, taken as centred on the length.
    double lw = p("sdLidW") / 2, zs = -(H - p("sdSkirtH")), jw = lw - p("sdJunkIn");
    PY(new double[][] { new double[] { W2, 0 }, new double[] { W2, -sf }, new double[] { W2 - run, -wd }, new double[] { cw, -wd }, new double[] { cw, zs }, new double[] { lw, zs }, new double[] { lw, -H },
      new double[] { -lw, -H }, new double[] { -lw, zs }, new double[] { -cw, zs },
      new double[] { -cw, -wd }, new double[] { -(W2 - run), -wd }, new double[] { -W2, -sf }, new double[] { -W2, 0 } }, -L2, L2, false, "housing");
    PY(new double[][] { new double[] { jw, -H + 0.5 }, new double[] { jw, -H - p("sdJunkH") }, new double[] { -jw, -H - p("sdJunkH") }, new double[] { -jw, -H + 0.5 } },
      p("sdHandleY") - p("sdJunkLen") / 2, p("sdHandleY") + p("sdJunkLen") / 2, false, "hanger hardware");
    log.AppendLine(String.Format("  housing: driver channel body {0:F1} wide, lid {1:F1} wide, lid top {2:F0} behind the front edge; wing to lid top {3:F1}", 2 * cw, 2 * lw, H, H - wd));
    Finish(path, "lb_housing", 0.86, 0.86, 0.84, imgDir, "*Isometric", 7);
  }
  static void BuildDiffuser(string path, string imgDir) {
    if (!OpenOrNew(path)) return;
    Lay a = L(); sgn = 1;
    PZ(Rect(-p("diffW") / 2, -p("diffL") / 2, p("diffW") / 2, p("diffL") / 2), p("gap"), a.zf, false, "diffuser");
    finTransp = 0.25; Finish(path, "lb_diffuser", 0.97, 0.97, 0.95, imgDir, "*Isometric", 7); finTransp = 0;
  }
  static void BuildChannel(string path, string imgDir, bool side) {
    if (!OpenOrNew(path)) return;
    Lay a = L(); sgn = 1;
    double W2 = p("lightW") / 2, L2 = p("lightL") / 2;
    if (side) {
      double half = L2 + a.ys;
      PY(new double[][] { new double[] { W2 + a.tipX, a.zRearOut }, new double[] { W2 + a.webOutX, a.zRearOut }, new double[] { W2 + a.webOutX, a.zFront }, new double[] { W2 + a.tipX, a.zFront },
        new double[] { W2 + a.tipX, a.zf }, new double[] { W2 + a.webInX, a.zf }, new double[] { W2 + a.webInX, a.zRearIn }, new double[] { W2 + a.tipX, a.zRearIn } }, -half, half, false, "side channel");
      log.AppendLine(String.Format("  side channel length {0:F1}", 2 * half));
    } else {
      double half = W2 + a.xe;
      PX(new double[][] { new double[] { L2 + a.tipY, a.zRearOut }, new double[] { L2 + a.webOutY, a.zRearOut }, new double[] { L2 + a.webOutY, a.zFront }, new double[] { L2 + a.tipY, a.zFront },
        new double[] { L2 + a.tipY, a.zf }, new double[] { L2 + a.webInY, a.zf }, new double[] { L2 + a.webInY, a.zRearIn }, new double[] { L2 + a.tipY, a.zRearIn } }, -half, half, false, "end channel");
      log.AppendLine(String.Format("  end channel length {0:F1}", 2 * half));
    }
    Finish(path, side ? "lb_channel_side" : "lb_channel_end", 0.74, 0.75, 0.77, imgDir, "*Isometric", 7);
  }
  static MathTransform Xf(double[] rot, double tx, double ty, double tz) {
    MathUtility mu = (MathUtility)sw.GetMathUtility();
    return (MathTransform)mu.CreateTransform(new double[] { rot[0], rot[1], rot[2], rot[3], rot[4], rot[5], rot[6], rot[7], rot[8], tx * MM, ty * MM, tz * MM, 1, 0, 0, 0 });
  }
  static Component2 Place(AssemblyDoc asm, ModelDoc2 adoc, string file, MathTransform t) {
    int e = 0, w = 0;
    if (!System.IO.File.Exists(file)) { log.AppendLine("!! missing " + file); return null; }
    sw.OpenDoc6(file, (int)swDocumentTypes_e.swDocPART, (int)swOpenDocOptions_e.swOpenDocOptions_Silent, "", ref e, ref w);
    sw.ActivateDoc3(adoc.GetTitle(), false, (int)swRebuildOnActivation_e.swDontRebuildActiveDoc, ref e);
    Component2 cmp = (Component2)asm.AddComponent5(file, (int)swAddComponentConfigOptions_e.swAddComponentConfigOptions_CurrentSelectedConfig, "", false, "", 0, 0, 0);
    if (cmp == null) { log.AppendLine("!! could not add " + file); return null; }
    adoc.ClearSelection2(true); cmp.Select4(false, null, false); asm.UnfixComponent();
    cmp.Transform2 = t;
    adoc.ClearSelection2(true); cmp.Select4(false, null, false); asm.FixComponent();
    double[] b = (double[])cmp.GetBox(false, false);
    log.AppendLine(String.Format("  {0,-26} x {1,7:F1}..{4,7:F1}  y {2,7:F1}..{5,7:F1}  z {3,7:F1}..{6,7:F1}", System.IO.Path.GetFileNameWithoutExtension(file), b[0] * 1000, b[1] * 1000, b[2] * 1000, b[3] * 1000, b[4] * 1000, b[5] * 1000));
    return cmp;
  }
  // Perspective pictures of the whole assembly. Each view: file name, a standard view to start from and its id, turn about
  // the screen's vertical and tilt about its horizontal (radians), and a zoom factor after fitting. The assembly is not
  // saved here and perspective is switched off again at the end. lightbox_crop.py trims the pictures to the model.
  public static string ViewSpec = "";
  static void AssemblyViews(string dir, string imgDir) {
    int e = 0, w = 0;
    string path = dir + SEP + "lb_light_box.SLDASM";
    if (imgDir == "") { log.AppendLine("!! views: give -ImgDir"); return; }
    if (!System.IO.File.Exists(path)) { log.AppendLine("!! views: no assembly yet; run -What assembly first"); return; }
    ModelDoc2 adoc = (ModelDoc2)sw.OpenDoc6(path, (int)swDocumentTypes_e.swDocASSEMBLY, (int)swOpenDocOptions_e.swOpenDocOptions_Silent, "", ref e, ref w);
    if (adoc == null) { log.AppendLine("!! could not open the assembly, err " + e); return; }
    adoc = (ModelDoc2)sw.ActivateDoc3(adoc.GetTitle(), false, (int)swRebuildOnActivation_e.swRebuildActiveDoc, ref e);
    try { ((ModelView)adoc.ActiveView).FrameState = (int)swWindowState_e.swWindowMaximized; } catch (Exception) { }
    string spec = ViewSpec != "" ? ViewSpec : "assem_persp_front.jpg,*Front,1,0.60,0.30,1.12;assem_persp_back.jpg,*Back,2,0.60,0.30,1.12;assem_persp_side.jpg,*Right,4,0.45,0.18,1.12";
    System.Globalization.CultureInfo ci = System.Globalization.CultureInfo.InvariantCulture;
    foreach (string one in spec.Split(';')) {
      string[] v = one.Split(','); if (v.Length < 6) { log.AppendLine("!! views: bad entry " + one); continue; }
      adoc.ShowNamedView2(v[1], int.Parse(v[2]));
      ModelView mv = (ModelView)adoc.ActiveView;
      mv.AddPerspective(); bool pers = mv.HasPerspective();
      mv.RotateAboutCenter(double.Parse(v[4], ci), double.Parse(v[3], ci));
      adoc.ViewZoomtofit2(); mv.ZoomByFactor(double.Parse(v[5], ci)); adoc.GraphicsRedraw2();
      bool ok = adoc.Extension.SaveAs(imgDir + SEP + v[0], 0, (int)swSaveAsOptions_e.swSaveAsOptions_Silent | (int)swSaveAsOptions_e.swSaveAsOptions_Copy, null, ref e, ref w);
      log.AppendLine(String.Format("  view {0}: from {1}, turn {2}, tilt {3}, zoom {4}; perspective {5}, {6} object sizes away; saved {7}", v[0], v[1], v[3], v[4], v[5], pers, mv.ObjectSizesAway, ok));
    }
    ((ModelView)adoc.ActiveView).RemovePerspective();
    adoc.ShowNamedView2("*Isometric", 7); adoc.ViewZoomtofit2();
  }
  static void BuildAssembly(string dir, string imgDir) {
    int e = 0, w = 0;
    string path = dir + SEP + "lb_light_box.SLDASM";
    double[] I = { 1, 0, 0, 0, 1, 0, 0, 0, 1 }, R = { -1, 0, 0, 0, -1, 0, 0, 0, 1 };   // R: half a turn about Z
    double W2 = p("lightW") / 2, L2 = p("lightL") / 2;
    ModelDoc2 adoc;
    if (System.IO.File.Exists(path)) {
      adoc = (ModelDoc2)sw.OpenDoc6(path, (int)swDocumentTypes_e.swDocASSEMBLY, (int)swOpenDocOptions_e.swOpenDocOptions_Silent, "", ref e, ref w);
      if (adoc == null) { log.AppendLine("!! could not open the assembly, err " + e); return; }
      adoc = (ModelDoc2)sw.ActivateDoc3(adoc.GetTitle(), false, (int)swRebuildOnActivation_e.swRebuildActiveDoc, ref e);
      adoc.ForceRebuild3(false);
      log.AppendLine("assembly: already exists; reopened and rebuilt (component positions are as first placed)");
    } else {
      string tpl = sw.GetUserPreferenceStringValue((int)swUserPreferenceStringValue_e.swDefaultTemplateAssembly);
      adoc = (ModelDoc2)sw.NewDocument(tpl, 0, 0, 0);
      if (adoc == null) { log.AppendLine("!! could not start an assembly"); return; }
      AssemblyDoc asm = (AssemblyDoc)adoc;
      Place(asm, adoc, dir + SEP + "lb_housing.SLDPRT", Xf(I, 0, 0, 0));
      Place(asm, adoc, dir + SEP + "lb_diffuser.SLDPRT", Xf(I, 0, 0, 0));
      Place(asm, adoc, dir + SEP + "lb_channel_side.SLDPRT", Xf(I, 0, 0, 0));
      Place(asm, adoc, dir + SEP + "lb_channel_side.SLDPRT", Xf(R, 0, 0, 0));
      Place(asm, adoc, dir + SEP + "lb_channel_end.SLDPRT", Xf(I, 0, 0, 0));
      Place(asm, adoc, dir + SEP + "lb_channel_end.SLDPRT", Xf(R, 0, 0, 0));
      // corners: hand A as built at (+X, +Y); the diagonal corner is the same part turned half round; hand B for the other two
      Place(asm, adoc, dir + SEP + "lb_corner_block_A.SLDPRT", Xf(I, W2, L2, 0));
      Place(asm, adoc, dir + SEP + "lb_corner_block_A.SLDPRT", Xf(R, -W2, -L2, 0));
      Place(asm, adoc, dir + SEP + "lb_corner_block_B.SLDPRT", Xf(I, -W2, L2, 0));
      Place(asm, adoc, dir + SEP + "lb_corner_block_B.SLDPRT", Xf(R, W2, -L2, 0));
      Place(asm, adoc, dir + SEP + "lb_bracket_A.SLDPRT", Xf(I, W2, L2, 0));      // top corners: plain brackets
      Place(asm, adoc, dir + SEP + "lb_bracket_B.SLDPRT", Xf(I, -W2, L2, 0));
      Place(asm, adoc, dir + SEP + "lb_foot_A.SLDPRT", Xf(R, -W2, -L2, 0));       // bottom corners: feet
      Place(asm, adoc, dir + SEP + "lb_foot_B.SLDPRT", Xf(R, W2, -L2, 0));
      adoc.ClearSelection2(true);
      adoc.EditRebuild3();
      bool ok = adoc.Extension.SaveAs(path, 0, (int)swSaveAsOptions_e.swSaveAsOptions_Silent, null, ref e, ref w);
      log.AppendLine("assembly: saved " + ok + (e != 0 ? " err " + e : ""));
    }
    // spacers in the assembly: added to an existing file too, if it has none. They sit inside the channel slots behind
    // the diffuser, so they only show with a channel hidden or in a section view.
    {
      AssemblyDoc asm2 = (AssemblyDoc)adoc; Lay a = L();
      int have = 0; object[] comps = (object[])asm2.GetComponents(true);
      if (comps != null) foreach (object o in comps) if (((Component2)o).Name2.StartsWith("lb_spacer")) have++;
      if (have == 0) {
        string sp = dir + SEP + "lb_spacer.SLDPRT";
        double len = p("spacerLen"), xw = W2 + a.webInX - 0.1, yw = L2 + a.webInY - 0.1;
        int ns = (int)p("spacerPerSide"), ne = (int)p("spacerPerEnd");
        double freeS = 2 * (L2 + a.ys - p("tongueLen")), gapS = (freeS - ns * len) / (ns + 1), freeE = 2 * (W2 + a.xe - p("tongueLen")), gapE = (freeE - ne * len) / (ne + 1);
        for (int i = 0; i < ns; i++) {
          double y0 = -freeS / 2 + gapS + i * (len + gapS);           // start of this spacer along the side channel
          Place(asm2, adoc, sp, Xf(new double[] { 0, 1, 0, -1, 0, 0, 0, 0, 1 }, xw, y0, a.zb));          // +X side: spacer x up the channel, its y into the slot
          Place(asm2, adoc, sp, Xf(new double[] { 0, -1, 0, 1, 0, 0, 0, 0, 1 }, -xw, -y0, a.zb));        // -X side
        }
        for (int i = 0; i < ne; i++) {
          double x0 = -freeE / 2 + gapE + i * (len + gapE);
          Place(asm2, adoc, sp, Xf(new double[] { -1, 0, 0, 0, -1, 0, 0, 0, 1 }, -x0, yw, a.zb));        // +Y end
          Place(asm2, adoc, sp, Xf(new double[] { 1, 0, 0, 0, 1, 0, 0, 0, 1 }, x0, -yw, a.zb));          // -Y end
        }
        adoc.ClearSelection2(true); adoc.EditRebuild3();
        log.AppendLine("assembly: " + (2 * ns + 2 * ne) + " spacers added");
      } else log.AppendLine("assembly: " + have + " spacers already in it");
    }
    {
      AssemblyDoc asm3 = (AssemblyDoc)adoc; int haveB = 0, haveL = 0, gone1 = 0; object[] comps = (object[])asm3.GetComponents(true);
      // The two-cheek handle of Nov 23 (lb_handle_A, _B, _bar) is superseded: take it out if it is there.
      int gone = 0;
      if (comps != null) foreach (object o in comps) {
        Component2 c = (Component2)o; string nm = c.Name2;
        if (nm.StartsWith("lb_handle")) { adoc.ClearSelection2(true); c.Select4(false, null, false); if (adoc.Extension.DeleteSelection2(0)) gone++; else log.AppendLine("  !! could not remove " + nm); }
        if (nm.StartsWith("lb_saddle_handle")) { adoc.ClearSelection2(true); c.Select4(false, null, false); if (adoc.Extension.DeleteSelection2(0)) gone1++; else log.AppendLine("  !! could not remove " + nm); }
        if (nm.StartsWith("lb_saddle_base")) haveB++;
        if (nm.StartsWith("lb_bail")) haveL++;
      }
      if (gone > 0) log.AppendLine("assembly: old two-cheek handle removed (" + gone + " components)");
      if (gone1 > 0) log.AppendLine("assembly: one-piece saddle handle removed");
      // Two-piece handle (Nov 28), both parts in the saddle frame: x along the channel (global Y), y across (global X),
      // z away from the lamp (global -Z); origin on top of the lid, midway between the four inserts.
      MathTransform ht = Xf(new double[] { 0, 1, 0, 1, 0, 0, 0, 0, -1 }, 0, p("sdHandleY"), -p("lightH"));
      if (haveB == 0) { Place(asm3, adoc, dir + SEP + "lb_saddle_base.SLDPRT", ht); log.AppendLine("assembly: saddle base added, " + p("sdHandleY").ToString("F0") + " from the middle of the length (ASSUMED; the insert position along the lamp has not been measured)"); }
      else log.AppendLine("assembly: saddle base already in it");
      if (haveL == 0) { Place(asm3, adoc, dir + SEP + "lb_bail.SLDPRT", ht); log.AppendLine("assembly: bail added"); }
      else log.AppendLine("assembly: bail already in it");
      adoc.ClearSelection2(true); adoc.EditRebuild3();
    }
    if (imgDir != "") {
      try { ((ModelView)adoc.ActiveView).FrameState = (int)swWindowState_e.swWindowMaximized; } catch (Exception) { }   // a reopened assembly comes up in a small window
      foreach (string[] v in new string[][] { new string[] { "*Isometric", "7", "assem_iso.jpg" }, new string[] { "*Front", "1", "assem_front.jpg" }, new string[] { "*Back", "2", "assem_back.jpg" },
          new string[] { "*Right", "4", "assem_side.jpg" }, new string[] { "*Bottom", "6", "assem_bottom.jpg" } }) {
        adoc.ShowNamedView2(v[0], int.Parse(v[1])); adoc.ViewZoomtofit2(); adoc.GraphicsRedraw2();
        adoc.Extension.SaveAs(imgDir + SEP + v[2], 0, (int)swSaveAsOptions_e.swSaveAsOptions_Silent | (int)swSaveAsOptions_e.swSaveAsOptions_Copy, null, ref e, ref w);
      }
      // close-ups of a top corner and a bottom corner (model metres: two opposite corners of the box to fill the window)
      double W2m = p("lightW") / 2 * MM, L2m = p("lightL") / 2 * MM;
      foreach (string[] v in new string[][] { new string[] { "*Front", "1", "corner_top_front.jpg", "1" }, new string[] { "*Back", "2", "corner_top_back.jpg", "1" },
          new string[] { "*Front", "1", "corner_bottom_front.jpg", "-1" } }) {
        double sy = double.Parse(v[3]);
        adoc.ShowNamedView2(v[0], int.Parse(v[1]));
        adoc.ViewZoomTo2(W2m - 0.085, sy * (L2m - 0.085), -0.06, W2m + 0.03, sy * (L2m + 0.03), 0.05);
        adoc.GraphicsRedraw2();
        adoc.Extension.SaveAs(imgDir + SEP + v[2], 0, (int)swSaveAsOptions_e.swSaveAsOptions_Silent | (int)swSaveAsOptions_e.swSaveAsOptions_Copy, null, ref e, ref w);
      }
      adoc.ShowNamedView2("*Isometric", 7); adoc.ViewZoomtofit2();
    }
    adoc.Save3((int)swSaveAsOptions_e.swSaveAsOptions_Silent, ref e, ref w);
  }

  // ---------------------------------------------------------------- carry handle: two cheeks and a round bar across the top
  // A cheek is a flat plate on the outside of a TOP bracket's leg, held by the same two M3 screws (longer) that hold the
  // leg to the corner cap. A lip hooks under the bottom of the leg, so the lift goes cheek -> leg -> pad -> M6 insert in
  // the housing; the screws only hold the cheek on. A stem runs up past the top end to a boss with a blind socket.
  // The bar (dowel or tube, gripD) sits in the two sockets and is trapped between the cheeks: no fastener on it.
  // Corner-local frame of a top corner (+y is up, past the top end). Prints outside face down: no supports.
  static void BuildHandle(string path, string imgDir, string tag) {
    if (!OpenOrNew(path)) return;
    Lay a = L();
    double t = p("brkT"), bw = p("brkW"), y1 = a.yi - bw / 2, y2 = a.yi + bw / 2, xo = a.jog + t;
    double ct = p("cheekT"), yBar = p("handleUp"), zBar = p("handleZ"), gd = p("gripD"), rb = gd / 2 + p("bossWall"), bl = p("bossLen");
    double zA = a.zLeg - bw, zB = a.zLeg, yL = y1 - p("lipH") - 0.3, sp = p("brkScrewSpan") / 2;
    PX(new double[][] { new double[] { yL, zA }, new double[] { yL, zB }, new double[] { y2 + 10, zB }, new double[] { yBar, zBar + rb }, new double[] { yBar, zBar - rb }, new double[] { y2 - 6, zA } },
      xo, xo + ct, false, "cheek");
    CX(new double[][] { new double[] { yBar, zBar, 2 * rb } }, xo - bl, xo + ct, false, "boss");
    PX(Rect(yL, zA, y1 - 0.3, zB), xo - p("lipDeep"), xo + 0.5, false, "lip under the leg");
    CX(new double[][] { new double[] { yBar, zBar, gd + p("gripClr") } }, xo - bl - 1, xo + ct - p("socketFloor"), true, "socket");
    CX(new double[][] { new double[] { a.yi - sp, a.zScrew, p("screwClrD") }, new double[] { a.yi + sp, a.zScrew, p("screwClrD") } }, xo - 1, xo + ct + 1, true, "screw holes");
    Fil(4, "cheek corners", V(xo + ct / 2, yL, zA), V(xo + ct / 2, yL, zB));
    Fil(12, "stem blend", V(xo + ct / 2, y2 + 10, zB), V(xo + ct / 2, y2 - 6, zA));
    Fil(p("insideR"), "boss root", V(xo, yBar - rb, zBar));
    Cham(p("bedChamSmall"), "bed face chamfer", V(xo + ct, a.yi, a.zScrew + 5));
    double barLen = p("lightW") + 2 * (xo + ct - p("socketFloor")) - 2 * p("barEndClr"), depth = bl + ct - p("socketFloor");
    double F = p("lampWeightN") / 2, arm = Math.Max(0, zA - zBar), S = F * arm / Math.Max(1, a.zScrew - zA);
    log.AppendLine(String.Format("  handle: bar {0:F1} dia, CUT {1:F0} mm ({2:F2} in); sockets {3:F1} deep; bar centre {4:F0} above the top end, {5:F0} behind the front of the housing", gd, barLen, barLen / 25.4, depth, yBar, -zBar));
    log.AppendLine(String.Format("  handle: {0:F0} mm of finger room between the bar and the top of the corner caps; boss {1:F1} dia", yBar - gd / 2 - a.bumpY, 2 * rb));
    log.AppendLine(String.Format("  handle: {0:F1} N per cheek at rest; lip takes it under the leg; bar is {1:F0} behind the lip, so the two M3 see {2:F0} N of shear between them ({3:F0} N at 3 g)", F, arm, S, 3 * S));
    log.AppendLine(String.Format("  handle: screws are M3 x {0:F0} here ({1:F0} cheek + {2:F0} leg + 5 in the insert); lamp hangs {3:F1} deg off plumb from the bar", Math.Ceiling((ct + t + 5) / 2) * 2, ct, t,
      Math.Atan2(Math.Abs(zBar + 33), p("lightL") / 2 + yBar) * 180 / Math.PI));
    if (yBar - gd / 2 - a.bumpY < 28) log.AppendLine("  !! under 28 mm of finger room under the bar");
    if (xo - p("lipDeep") < a.bumpX + 0.5) log.AppendLine("  !! lip reaches the corner cap");
    Finish(path, tag, 0.15, 0.2, 0.35, imgDir, "*Isometric", 7);
  }
  static void BuildBar(string path, string imgDir) {
    if (!OpenOrNew(path)) return;
    Lay a = L(); sgn = 1;
    double xo = a.jog + p("brkT"), half = p("lightW") / 2 + xo + p("cheekT") - p("socketFloor") - p("barEndClr");
    CX(new double[][] { new double[] { p("lightL") / 2 + p("handleUp"), p("handleZ"), p("gripD") } }, -half, half, false, "bar");   // stand-in, global frame
    Finish(path, "lb_handle_bar", 0.72, 0.6, 0.42, imgDir, "*Isometric", 7);
  }

  // ---------------------------------------------------------------- saddle handle on the back of the driver channel (Nov 24)
  // One printed piece. A saddle sits on the channel lid, over the hanger plate and its hardware, with a leg down each
  // side to the two M6 inserts there (four screws). A bail of round bar stands on the saddle; the hand goes through
  // across the channel. Replaces the two-cheek handle concept above.
  // Own frame: x along the channel (0 midway between the inserts), y across it (0 on the centre line), z = 0 on the
  // top of the lid, +z away from the lamp. Prints as modelled, legs on the bed.
  // The legs do NOT step in under the lid to reach the inserts. Printed this way up a leg bends across its layers,
  // so nothing asks it to flex: the legs clear the lid by sdLidClr. Since Nov 28 a rail inside each leg takes up the
  // gap to the insert flanges (it was a loose washer on each insert), and the saddle slides on over the END of the channel.
  class Sd { public double hl, yi, yo, yr, zr, zt, r, R, xl, xa, zc, xe, zBot, zLip, zi, xs, hf, hw; }
  static Sd SdL() {
    Sd s = new Sd();
    s.hl = p("sdLidW") / 2; s.yi = s.hl + p("sdLidClr"); s.yo = s.yi + p("sdLegT");
    s.yr = s.hl - p("sdJunkIn") + p("sdJunkSide"); s.zr = p("sdRecessH"); s.zt = s.zr + p("sdRoofT");
    s.r = p("sdGripD") / 2; s.R = p("sdBendR"); s.xl = p("sdOpenL") / 2 + s.r; s.xa = s.xl - s.R; s.zc = s.zt + p("sdOpenH") + s.r;
    s.xe = s.xl + s.r + p("sdBaseR") + p("sdEndMargin");
    s.zi = -p("sdInsDown"); s.zBot = s.zi - p("sdLegBelow"); s.zLip = -p("sdLipH"); s.xs = p("sdInsSpan") / 2;
    s.hf = p("sdFlangeSpan") / 2;   /* measured directly over gauge blocks, Nov 28; sdInsRecess is the older depth reading it replaces */ s.hw = s.hl - p("sdLidStep");
    return s;
  }
  // cylinders along y: each entry {x, z, dia}
  static Feature CY(double[][] xzd, double y1, double y2, bool cut, string name) {
    double ym = (y1 + y2) / 2;
    Open(PlaneAt(1, ym));
    foreach (double[] c in xzd) Circle(V(c[0], ym, c[1]), c[2]);
    Feature f = ExtrudeMid(Close(name + " sketch"), y2 - y1, cut);
    Name(f, name);
    return f;
  }
  // slot cut along y: w wide (x), centre (x0, z0), the centre can move fl each way in z
  static Feature SlotY(double x0, double z0, double w, double fl, double y1, double y2, string name) {
    double ym = (y1 + y2) / 2, r = w / 2;
    Open(PlaneAt(1, ym));
    Ln(V(x0 - r, ym, z0 - fl), V(x0 - r, ym, z0 + fl));
    CircArcM(V(x0, ym, z0 + fl), V(x0 - r, ym, z0 + fl), V(x0, ym, z0 + fl + r), V(x0 + r, ym, z0 + fl));
    Ln(V(x0 + r, ym, z0 + fl), V(x0 + r, ym, z0 - fl));
    CircArcM(V(x0, ym, z0 - fl), V(x0 + r, ym, z0 - fl), V(x0, ym, z0 - fl - r), V(x0 - r, ym, z0 - fl));
    Feature f = ExtrudeMid(Close(name + " sketch"), y2 - y1, true);
    Name(f, name);
    return f;
  }
  static double FaceDist(double[] q) {
    object[] bodies = (object[])((PartDoc)doc).GetBodies2((int)swBodyType_e.swSolidBody, true);
    double best = 1e9;
    if (bodies != null) foreach (Body2 bd in bodies) {
      object[] fs = (object[])bd.GetFaces(); if (fs == null) continue;
      foreach (object o in fs) {
        double[] c = (double[])((Face2)o).GetClosestPointOn(q[0] * MM, q[1] * MM, q[2] * MM); if (c == null) continue;
        double dd = Math.Sqrt((c[0] - q[0] * MM) * (c[0] - q[0] * MM) + (c[1] - q[1] * MM) * (c[1] - q[1] * MM) + (c[2] - q[2] * MM) * (c[2] - q[2] * MM));
        if (dd < best) best = dd;
      }
    }
    return best / MM;
  }
  // quarter of a torus joining the end of the grip bar (at x = xa, centre height zc) to the top of a bail leg.
  // Which way a blind revolve turns is not something to trust: build it, look for the outside of the bend, flip if it is not there.
  static void Elbow(double xa, double zc, double R, double d, int side, string name) {
    double c45 = Math.Sqrt(0.5);
    for (int attempt = 0; attempt < 2; attempt++) {
      Open(PlaneAt(0, xa));
      Circle(V(xa, 0, zc), d);
      double[] a0 = S(V(xa, -30, zc - R)), a1 = S(V(xa, 30, zc - R));
      SketchSegment axis = (SketchSegment)doc.SketchManager.CreateCenterLine(a0[0], a0[1], a0[2], a1[0], a1[1], a1[2]);
      Feature sk = Close(name + " sketch");
      doc.ClearSelection2(true);
      sk.Select2(false, 0);
      SelectData sd = (SelectData)((SelectionMgr)doc.SelectionManager).CreateSelectData();
      sd.Mark = 16;
      if (axis != null) axis.Select4(true, sd);
      Feature f = (Feature)doc.FeatureManager.FeatureRevolve2(true, true, false, false, attempt == 1, false,
        (int)swEndConditions_e.swEndCondBlind, 0, Math.PI / 2, 0, false, false, 0, 0, 0, 0, 0, true, true, true);
      if (f == null) { log.AppendLine("  !! " + name + ": revolve returned nothing (attempt " + attempt + ")"); doc.ClearSelection2(true); sk.Select2(false, 0); doc.Extension.DeleteSelection2(0); continue; }
      double miss = FaceDist(V(xa + side * (R + d / 2) * c45, 0, zc - R + (R + d / 2) * c45));
      if (miss < 0.05) { f.Name = name; return; }
      doc.ClearSelection2(true); f.Select2(false, 0);
      doc.Extension.DeleteSelection2((int)swDeleteSelectionOptions_e.swDelete_Absorbed);
    }
    log.AppendLine("  !! " + name + ": could not turn the elbow the right way");
  }
  static void BuildSaddle(string path, string imgDir) {
    if (!OpenOrNew(path)) return;
    sgn = 1; Sd s = SdL();
    double lc = p("sdLeadCham");
    PX(new double[][] { new double[] { s.yo, s.zBot }, new double[] { s.yo, s.zt }, new double[] { -s.yo, s.zt }, new double[] { -s.yo, s.zBot },
      new double[] { -s.yi - lc, s.zBot }, new double[] { -s.yi, s.zBot + lc }, new double[] { -s.yi, 0 }, new double[] { -s.yr, 0 }, new double[] { -s.yr, s.zr },
      new double[] { s.yr, s.zr }, new double[] { s.yr, 0 }, new double[] { s.yi, 0 }, new double[] { s.yi, s.zBot + lc }, new double[] { s.yi + lc, s.zBot } }, -s.xe, s.xe, false, "saddle");
    // legs: full depth only round the inserts, then up a printable slope to a short lip that runs to the ends
    double Lb = p("sdLegHalf"), run = (s.zLip - s.zBot) / Math.Tan(p("sdSkirtSlope") * Math.PI / 180);
    foreach (int e in new int[] { 1, -1 })
      PY(new double[][] { new double[] { e * Lb, s.zBot - 1 }, new double[] { e * Lb, s.zBot }, new double[] { e * (Lb + run), s.zLip }, new double[] { e * (s.xe + 1), s.zLip }, new double[] { e * (s.xe + 1), s.zBot - 1 } },
        -s.yo - 1, s.yo + 1, true, e > 0 ? "skirt cut +x" : "skirt cut -x");
    // rails inside the legs, standing in for the loose spacer washers. Full height from sdBossTop below the lid down to
    // the bed (no overhang), a 45 deg slope on top, a lead-in ramp at each end for sliding on along the channel.
    double pr = s.yi - s.hf - p("sdBossClr"), zT = -p("sdBossTop"), xr = p("sdBossHalf"), ld = p("sdBossLead");
    foreach (int e in new int[] { 1, -1 }) {
      string tg = e > 0 ? " +y" : " -y";
      PZ(new double[][] { new double[] { -xr, e * (s.yi + 1.5) }, new double[] { -xr, e * s.yi }, new double[] { -xr + ld, e * (s.yi - pr) }, new double[] { xr - ld, e * (s.yi - pr) },
        new double[] { xr, e * s.yi }, new double[] { xr, e * (s.yi + 1.5) } }, s.zBot, zT + pr, false, "rail" + tg);
      PX(new double[][] { new double[] { e * (s.yi - pr - 1), zT - 1 }, new double[] { e * s.yi, zT + pr }, new double[] { e * (s.yi - pr - 1), zT + pr } }, -xr - 1, xr + 1, true, "rail top slope" + tg);
      PX(new double[][] { new double[] { e * (s.yi - pr - 0.5), s.zBot + lc + 0.5 }, new double[] { e * (s.yi - pr + lc + 0.5), s.zBot - 0.5 }, new double[] { e * (s.yi - pr - 0.5), s.zBot - 0.5 } }, -xr - 1, xr + 1, true, "rail bed chamfer" + tg);
    }
    // bail: two round legs, a round grip, and a quarter torus at each corner
    Cyls(new double[][] { new double[] { s.xl, 0, 2 * s.r }, new double[] { -s.xl, 0, 2 * s.r } }, s.zt - 1, s.zc - s.R, false, "bail legs");
    CX(new double[][] { new double[] { 0, s.zc, 2 * s.r } }, -s.xa, s.xa, false, "grip bar");
    Elbow(s.xa, s.zc, s.R, 2 * s.r, 1, "elbow +x");
    Elbow(-s.xa, s.zc, s.R, 2 * s.r, -1, "elbow -x");
    SlotY(s.xs, s.zi, p("sdSlotW"), p("sdSlotFloat"), -s.yo - 1, s.yo + 1, "M6 slots +x");
    SlotY(-s.xs, s.zi, p("sdSlotW"), p("sdSlotFloat"), -s.yo - 1, s.yo + 1, "M6 slots -x");
    FilC(p("sdBaseR"), "bail base +x", V(s.xl + s.r, 0, s.zt));
    FilC(p("sdBaseR"), "bail base -x", V(-s.xl - s.r, 0, s.zt));
    Fil(2.0, "recess corners", V(0, s.yr, s.zr), V(0, -s.yr, s.zr));
    Fil(1.0, "land corners", V(0, s.yi, 0), V(0, -s.yi, 0));
    Fil(3.0, "roof corners", V(s.xe, s.yo, 3), V(s.xe, -s.yo, 3), V(-s.xe, s.yo, 3), V(-s.xe, -s.yo, 3));
    FilC(p("sdEdgeR"), "roof top edge", V(0, s.yo, s.zt));
    ChamE(p("bedChamSmall"), "bed chamfer", V(0, s.yo, s.zBot), V(0, -s.yo, s.zBot));

    // ---- what the numbers mean
    double W = p("lampWeightN") + p("frameWeightN"), d = 2 * s.r, wall = 2.6;
    double Zsolid = Math.PI * d * d * d / 32, Zshell = Math.PI * (Math.Pow(d, 4) - Math.Pow(d - 2 * wall, 4)) / 64 / s.r;
    log.AppendLine(String.Format("  saddle: {0:F1} long, {1:F1} wide over the legs, {2:F1} tall as printed; top of the grip {3:F1} above the lid", 2 * s.xe, 2 * s.yo, s.zc + s.r - s.zBot, s.zc + s.r));
    log.AppendLine(String.Format("  hand opening {0:F1} x {1:F1} ({2:F2} x {3:F2} in), top corners R {4:F1}; grip {5:F1} dia, {6:F0} of it straight", p("sdOpenL"), p("sdOpenH"), p("sdOpenL") / 25.4, p("sdOpenH") / 25.4, s.R - s.r, d, 2 * s.xa));
    log.AppendLine(String.Format("  roof: lands {0:F1} wide on the lid each side; recess {1:F1} wide x {2:F1} high over hardware {3:F1} wide x {4:F1} high ({5:F1} clear above, {6:F1} each side), open at both ends",
      s.hl - s.yr, 2 * s.yr, s.zr, 2 * (s.hl - p("sdJunkIn")), p("sdJunkH"), s.zr - p("sdJunkH"), p("sdJunkSide")));
    double gap = p("sdLidClr") + p("sdInsRecess");
    log.AppendLine(String.Format("  legs: {0:F1} thick, inside faces {1:F2} apart: {2:F1} clear of the lid ({3:F2}) each side. No snap.", p("sdLegT"), 2 * s.yi, p("sdLidClr"), 2 * s.hl));
    double fdS = p("insFlangeD"), kS = 100 * 3 * p("sdLegT") / (2 * p("sdInsDown") * p("sdInsDown"));
    log.AppendLine(String.Format("  rails: {0:F2} proud inside each leg, from {1:F1} below the lid top down to the bed, {2:F0} long at full height + {3:F0} lead-in each end. Faces {4:F2} apart over flange faces {5:F2}: {6:F2} drawn clearance each side.",
      pr, -zT, 2 * (xr - ld), ld, 2 * (s.yi - pr), 2 * s.hf, p("sdBossClr")));
    log.AppendLine(String.Format("  rails: SLIDES ON OVER THE END OF THE CHANNEL (it no longer drops on); no spacer washers. The screws close {0:F2} in all: leg strain {1:F2} % if the two sides share it, {2:F2} % if one leg takes it all (across the layers)",
      2 * p("sdBossClr"), kS * p("sdBossClr"), kS * 2 * p("sdBossClr")));
    log.AppendLine(String.Format("  rails: the part that tucks in under the lid edge starts {0:F2} below the lid top; the flange top edge is at {1:F2}, so the skirt height (estimated {2:F1}) does not come into it",
      -(zT + pr - p("sdLidClr")), -s.zi - fdS / 2, p("sdSkirtH")));
    log.AppendLine(String.Format("  screws: M6 slots {0:F1} wide x {1:F1} tall at x +/-{2:F1}, centre {3:F1} below the lid top (measured Nov 25: 0.594 in to the top edge of the flange + half of 0.486), float {4:F1} up and down; {5:F1} of leg below the slot",
      p("sdSlotW"), p("sdSlotW") + 2 * p("sdSlotFloat"), s.xs, -s.zi, p("sdSlotFloat"), p("sdLegBelow") - p("sdSlotFloat") - p("sdSlotW") / 2));
    log.AppendLine(String.Format("  screws: leg {0:F1} + rail {1:F2} + 1/4 in washer under the head ~1.6 -> M6 x 15 puts {2:F1} into the insert past its flange face", p("sdLegT"), pr, 15 - p("sdLegT") - pr - 1.6));
    // carried face down: straight pull on the bail
    double Ls = s.yi + s.yo, cP = d + p("sdBaseR"), be = (s.xe - s.xl) + Ls / 2;
    double mRoof = W / 2 / 4 * (Ls - cP / 2), sRoof = mRoof / (be * p("sdRoofT") * p("sdRoofT") / 6);
    double sBar = W * p("sdOpenL") / 4 / Zshell;
    log.AppendLine(String.Format("  carried face down, {0:F0} N: grip bar {1:F1} MPa (along the strands; shell only, 6 walls); roof between the legs {2:F1} MPa (along the strands); bail legs and saddle legs in plain tension {3:F2} and {4:F2} MPa (across the layers)",
      W, sBar, sRoof, W / 2 / (Math.PI * s.r * s.r), W / 2 / (2 * Lb * p("sdLegT"))));
    // lifted by the handle with the lamp standing: the pull is along the bar
    double hB = s.zc - s.zt, mBase = 0.6 * W * hB / 2, sBase = mBase / Zshell;
    log.AppendLine(String.Format("  lifted with the lamp standing (pull along the bar): bail leg root {0:F1} MPa ACROSS THE LAYERS at rest, {1:F1} at 3 g (shell only; {2:F1} if solid). The R{3:F0} base fillet is there for this.",
      sBase, 3 * sBase, mBase / Zsolid, p("sdBaseR")));
    log.AppendLine(String.Format("  screws at rest: {0:F0} N each if friction is lost; bearing on the slot end {1:F2} MPa", W / 4, W / 4 / (6 * p("sdLegT"))));
    if (s.zr - p("sdJunkH") < 1.0) log.AppendLine("  !! recess is under 1 mm clear of the hardware on the lid");
    if (s.hl - s.yr < 6) log.AppendLine("  !! lands under 6 mm wide");
    if (-s.zBot > p("sdWallDown") - 2) log.AppendLine(String.Format("  !! leg bottom {0:F1} below the lid top, wall taken as {1:F1} tall", -s.zBot, p("sdWallDown")));
    if (p("sdLegBelow") - p("sdSlotFloat") - p("sdSlotW") / 2 < 5) log.AppendLine("  !! under 5 mm of leg below the slot");
    if (zT + pr - p("sdLidClr") > s.zi + fdS / 2 - 0.5) log.AppendLine("  !! the rail tucks under the lid edge above the top of the insert flange: it now depends on the skirt height, which is an estimate");
    if (pr < 0.3) log.AppendLine("  !! rail under 0.3 proud");
    if (xr > Lb) log.AppendLine("  !! rail longer than the foot of the leg");
    if (xr - ld < s.xs + fdS / 2 + p("sdSlotW") / 2 - 3 + 1) log.AppendLine("  !! rail at full height does not cover the insert flanges over the slot float");
    if (s.R <= s.r + 2) log.AppendLine("  !! bend radius too tight for the bar");
    saddleViews = true;
    Finish(path, "lb_saddle_handle", 0.15, 0.2, 0.35, imgDir, "*Isometric", 7);
    saddleViews = false;
  }

  // ---------------------------------------------------------------- two-piece handle (Nov 28)
  // The one-piece saddle handle above needed a forest of support under the roof and under the grip, and the grip
  // supports failed in the print. Split in two so that neither piece needs any:
  //   lb_saddle_base  the saddle alone, printed ROOF DOWN (flat top on the bed, legs going up as walls);
  //   lb_bail         the bail, printed LYING ON ITS SIDE, an octagonal bar so the bed-side edges are 45 deg chamfers.
  // Joint (Robert's idea): a shallow taper, glued. Each bail leg ends in a flat wedge tenon, tapered on the two faces
  // that look along the channel (drawn in plan when the bail lies down, so the taper comes from XY motion) and
  // parallel on the other two. It goes into a tapered socket through the roof. There is NO shoulder: the taper is the
  // only stop, so a size error becomes a seating height and nothing has to be held close.
  // Same frame as the one-piece handle. The bail is drawn sbSeatUp above the CAD-nominal seat. That was a guess that the
  // parts would close in. The coupons of Nov 29 said the opposite: the printed pair seats sbSeatHand (pushed by hand) to
  // sbSeatTap (tapped with a hammer) relative to size on size, both well BELOW it. So the tenon's tapered faces are
  // drawn sbTenonFat a side fat, which puts the real seat back where the bail is drawn. The socket is as the coupon.
  static double[] D2(double a, double b) { return new double[] { a, b }; }
  static Sd SbL() { Sd s = SdL(); s.zt = s.zr + p("sbRoofT"); s.zc = s.zt + p("sdOpenH") + s.r; return s; }
  class Sb { public double tn, Wm, zTip, zTap, zPl, dz, hy, kl, kh, eng, fat; }
  static Sb SbJ(Sd s) {
    Sb j = new Sb();
    j.tn = Math.Tan(p("sbTaperDeg") * Math.PI / 180);
    j.Wm = 2 * s.r - 2 * p("sbTaperAbove") * j.tn;                                  // socket width along the channel at the roof top
    j.zTip = s.zr + p("sbTipUp"); j.zTap = s.zt + p("sbTaperAbove"); j.zPl = s.zt + p("sbPlinthH");   // tenon heights at the CAD-nominal seat
    j.dz = p("sbSeatUp"); j.hy = s.r + p("sbSockClrY"); j.fat = p("sbTenonFat");
    j.kl = s.zr + p("sbKeyUp"); j.kh = j.kl + p("sbKeyH");
    j.eng = s.zt - (j.zTip + j.dz);
    return j;
  }
  static void SeatLog(Sd s, Sb j) {
    double up = j.fat / j.tn, tH = p("sbTipUp") + up + p("sbSeatHand"), tT = p("sbTipUp") + up + p("sbSeatTap"), dr = j.zTip + j.dz - s.zr;
    log.AppendLine(String.Format("  seat: tapered faces drawn {0:F2} a side fat of the socket at the drawn seat (an overlap in CAD, on purpose), which lifts the seat {1:F2}. Coupons of Nov 29, tenon not fat: tip {2:F2} out of the far face by hand, {3:F2} tapped.",
      j.fat - j.dz * j.tn, up, -(p("sbTipUp") + p("sbSeatHand")), -(p("sbTipUp") + p("sbSeatTap"))));
    log.AppendLine(String.Format("  seat: EXPECTED NOW: tip {0:F1} short of the far face by hand, {1:F1} tapped (drawn {2:F1}); plinth top {3:F1} and {4:F1} above the roof (drawn {5:F1}); glue grooves out of level by {6:F1} and {7:F1} of {8:F0}.",
      tH, tT, dr, j.zPl + j.dz - s.zt + tH - dr, j.zPl + j.dz - s.zt + tT - dr, j.zPl + j.dz - s.zt, Math.Abs(tH - dr), Math.Abs(tT - dr), p("sbKeyH")));
  }
  static void Socket(Sd s, Sb j, double c, string tg) {
    double T = s.zt - s.zr, mo = p("sbMoat"), md = p("sbMoatD"), kd = p("sbKeyDepth"), rh = p("sbRibH"), hk = j.Wm / 2 - (s.zt - j.kh) * j.tn;
    double hT = j.Wm / 2 + j.tn, hB = j.Wm / 2 - (T + 1) * j.tn;
    PY(new double[][] { D2(c - hT, s.zt + 1), D2(c + hT, s.zt + 1), D2(c + hB, s.zr - 1), D2(c - hB, s.zr - 1) }, -j.hy, j.hy, true, "socket" + tg);
    // a groove across each tapered wall: with the groove in the tenon it makes a cast-in-place epoxy key
    foreach (int d in new int[] { 1, -1 })
      PY(new double[][] { D2(c + d * (hk - 1.5), j.kl), D2(c + d * (hk + kd), j.kl), D2(c + d * (hk + kd), j.kh), D2(c + d * (hk - 1.5), j.kh) }, -j.hy, j.hy, true, "key groove" + tg + (d > 0 ? " a" : " b"));
    // the mouth is on the bed: a shallow step round it clears the squashed first layers and catches squeeze-out
    PZ(Rect(c - j.Wm / 2 - mo, -j.hy - mo, c + j.Wm / 2 + mo, j.hy + mo), s.zt - md, s.zt + 0.5, true, "mouth step" + tg);
    // crush ribs on the two parallel walls take up the clearance across the channel, so the bail cannot lean
    foreach (int d in new int[] { 1, -1 }) foreach (int q in new int[] { 1, -1 }) {
      double x0 = c + q * p("sbRibX"), yw = d * j.hy;
      PZ(new double[][] { D2(x0 - 0.6, yw + d * 0.3), D2(x0 + 0.6, yw + d * 0.3), D2(x0 + 0.6, yw), D2(x0, yw - d * rh), D2(x0 - 0.6, yw) }, s.zr, s.zt - 2.5, false, "crush rib" + tg + (d > 0 ? " +y" : " -y") + (q > 0 ? " a" : " b"));
    }
  }
  static void Tenon(Sd s, Sb j, double c, string tg) {
    // the tapered faces stand out by f a side (sbTenonFat), so they run out into the full width of the bar f/tan lower down
    double dz = j.dz, f = j.fat, zTapF = j.zTap + dz - f / j.tn, tc = p("sbTipCham"), cc = p("sbCornerCut"), kd = p("sbKeyDepth");
    double hTip = j.Wm / 2 - (s.zt - j.zTip) * j.tn + f, hkl = j.Wm / 2 - (s.zt - j.kl + dz) * j.tn + f;
    PY(new double[][] { D2(c - s.r, j.zPl + dz), D2(c + s.r, j.zPl + dz), D2(c + s.r, zTapF), D2(c + hTip + tc * j.tn, j.zTip + dz + tc), D2(c + hTip - tc, j.zTip + dz),
      D2(c - hTip + tc, j.zTip + dz), D2(c - hTip - tc * j.tn, j.zTip + dz + tc), D2(c - s.r, zTapF) }, -s.r, s.r, false, "plinth and tenon" + tg);
    // corners cut back: a printed socket bulges in its inside corners, and two of these edges sit on the bed
    foreach (int a in new int[] { 1, -1 }) foreach (int b in new int[] { 1, -1 })
      PZ(new double[][] { D2(c + a * (s.r - cc - 0.5), b * (s.r + 0.5)), D2(c + a * (s.r + 0.5), b * (s.r - cc - 0.5)), D2(c + a * (s.r + 0.5), b * (s.r + 0.5)) }, j.zTip + dz - 1, j.zPl + dz + 0.5, true,
        "tenon corner" + tg + (a > 0 ? " a" : " b") + (b > 0 ? " +y" : " -y"));
    // glue key groove in each tapered face: level with the socket groove at the seat as drawn
    foreach (int d in new int[] { 1, -1 })
      PY(new double[][] { D2(c + d * (hkl - kd), j.kl), D2(c + d * (hkl + 1.5), j.kl), D2(c + d * (hkl + 1.5), j.kh), D2(c + d * (hkl - kd), j.kh) }, -s.r - 1, s.r + 1, true, "key groove" + tg + (d > 0 ? " a" : " b"));
  }
  static void BuildSaddleBase(string path, string imgDir) {
    if (!OpenOrNew(path)) return;
    sgn = 1; Sd s = SbL(); Sb j = SbJ(s);
    double lc = p("sdLeadCham");
    PX(new double[][] { D2(s.yo, s.zBot), D2(s.yo, s.zt), D2(-s.yo, s.zt), D2(-s.yo, s.zBot), D2(-s.yi - lc, s.zBot), D2(-s.yi, s.zBot + lc), D2(-s.yi, 0), D2(-s.yr, 0), D2(-s.yr, s.zr),
      D2(s.yr, s.zr), D2(s.yr, 0), D2(s.yi, 0), D2(s.yi, s.zBot + lc), D2(s.yi + lc, s.zBot) }, -s.xe, s.xe, false, "saddle");
    double Lb = p("sdLegHalf"), run = (s.zLip - s.zBot) / Math.Tan(p("sdSkirtSlope") * Math.PI / 180);
    foreach (int e in new int[] { 1, -1 })
      PY(new double[][] { D2(e * Lb, s.zBot - 1), D2(e * Lb, s.zBot), D2(e * (Lb + run), s.zLip), D2(e * (s.xe + 1), s.zLip), D2(e * (s.xe + 1), s.zBot - 1) },
        -s.yo - 1, s.yo + 1, true, e > 0 ? "skirt cut +x" : "skirt cut -x");
    // rails inside the legs (as on the one-piece handle of Nov 28). Printed roof down, the 45 deg slope is the underside.
    double pr = s.yi - s.hf - p("sdBossClr"), zT = -p("sdBossTop"), xr = p("sdBossHalf"), ld = p("sdBossLead");
    foreach (int e in new int[] { 1, -1 }) {
      string tg = e > 0 ? " +y" : " -y";
      PZ(new double[][] { D2(-xr, e * (s.yi + 1.5)), D2(-xr, e * s.yi), D2(-xr + ld, e * (s.yi - pr)), D2(xr - ld, e * (s.yi - pr)), D2(xr, e * s.yi), D2(xr, e * (s.yi + 1.5)) }, s.zBot, zT + pr, false, "rail" + tg);
      PX(new double[][] { D2(e * (s.yi - pr - 1), zT - 1), D2(e * s.yi, zT + pr), D2(e * (s.yi - pr - 1), zT + pr) }, -xr - 1, xr + 1, true, "rail slope" + tg);
      PX(new double[][] { D2(e * (s.yi - pr - 0.5), s.zBot + lc + 0.5), D2(e * (s.yi - pr + lc + 0.5), s.zBot - 0.5), D2(e * (s.yi - pr - 0.5), s.zBot - 0.5) }, -xr - 1, xr + 1, true, "rail foot chamfer" + tg);
    }
    // sockets for the bail: tapered along the channel, parallel across it, right through the roof
    double T = s.zt - s.zr, mo = p("sbMoat"), md = p("sbMoatD"), kd = p("sbKeyDepth"), rh = p("sbRibH"), hk = j.Wm / 2 - (s.zt - j.kh) * j.tn;
    foreach (int e in new int[] { 1, -1 }) Socket(s, j, e * s.xl, e > 0 ? " +x" : " -x");
    SlotY(s.xs, s.zi, p("sdSlotW"), p("sdSlotFloat"), -s.yo - 1, s.yo + 1, "M6 slots +x");
    SlotY(-s.xs, s.zi, p("sdSlotW"), p("sdSlotFloat"), -s.yo - 1, s.yo + 1, "M6 slots -x");
    Fil(2.0, "recess corners", V(0, s.yr, s.zr), V(0, -s.yr, s.zr));
    Fil(1.0, "land corners", V(0, s.yi, 0), V(0, -s.yi, 0));
    Fil(3.0, "roof corners", V(s.xe, s.yo, 3), V(s.xe, -s.yo, 3), V(-s.xe, s.yo, 3), V(-s.xe, -s.yo, 3));
    ChamC(p("sbTopCham"), "roof top edge (on the bed)", V(0, s.yo, s.zt));
    ChamE(p("bedChamSmall"), "leg foot chamfer", V(0, s.yo, s.zBot), V(0, -s.yo, s.zBot));

    double W = p("lampWeightN") + p("frameWeightN"), fdS = p("insFlangeD"), kS = 100 * 3 * p("sdLegT") / (2 * p("sdInsDown") * p("sdInsDown"));
    log.AppendLine(String.Format("  saddle base: {0:F1} long, {1:F1} wide over the legs, {2:F1} tall. PRINTS ROOF DOWN, no support. Roof {3:F1} thick over the recess (was {4:F1}): the socket needs the depth.", 2 * s.xe, 2 * s.yo, s.zt - s.zBot, T, p("sdRoofT")));
    log.AppendLine(String.Format("  roof: lands {0:F1} wide on the lid each side; recess {1:F1} wide x {2:F1} high over hardware {3:F1} high ({4:F1} clear above), open at both ends", s.hl - s.yr, 2 * s.yr, s.zr, p("sdJunkH"), s.zr - p("sdJunkH")));
    log.AppendLine(String.Format("  rails: {0:F2} proud, faces {1:F2} apart over flange faces {2:F2}: {3:F2} drawn clearance each side (0 = size on size, Robert's call Nov 28: an error of either sign bends the legs, so aim at none). Slides on over the end of the channel. Each 0.1 a side, tight or loose, bends a leg {4:F2} % (across the layers)",
      pr, 2 * (s.yi - pr), 2 * s.hf, p("sdBossClr"), kS * 0.1));
    log.AppendLine(String.Format("  sockets at x +/-{0:F2}: {1:F2} along the channel at the roof top, {2:F2} at the bottom ({3:F1} deg a side), {4:F2} across; {5:F1} of roof left beyond each to the end",
      s.xl, j.Wm, j.Wm - 2 * T * j.tn, p("sbTaperDeg"), 2 * j.hy, s.xe - s.xl - j.Wm / 2 - mo));
    log.AppendLine(String.Format("  sockets: key groove {0:F1} tall x {1:F1} deep in each tapered wall, {2:F1} to {3:F1} above the lid; mouth step {4:F1} wide x {5:F1} deep; 4 crush ribs {6:F2} proud on the parallel walls",
      p("sbKeyH"), kd, j.kl, j.kh, mo, md, rh));
    log.AppendLine(String.Format("  screws: M6 slots {0:F1} wide x {1:F1} tall at x +/-{2:F1}, centre {3:F1} below the lid top; leg {4:F1} + rail {5:F2} + 1/4 in washer ~1.6 -> M6 x 15 puts {6:F1} into the insert",
      p("sdSlotW"), p("sdSlotW") + 2 * p("sdSlotFloat"), s.xs, -s.zi, p("sdLegT"), pr, 15 - p("sdLegT") - pr - 1.6));
    double Ls = s.yi + s.yo, be = (s.xe - s.xl) + Ls / 2, mRoof = W / 2 / 4 * (Ls - 2 * j.hy / 2);
    log.AppendLine(String.Format("  carried face down, {0:F0} N: roof between the legs {1:F1} MPa (along the strands)", W, mRoof / (be * T * T / 6)));
    if (s.zr - p("sdJunkH") < 1.0) log.AppendLine("  !! recess is under 1 mm clear of the hardware on the lid");
    if (zT + pr - p("sdLidClr") > s.zi + fdS / 2 - 0.5) log.AppendLine("  !! the rail tucks under the lid edge above the top of the insert flange");
    if (s.xe - s.xl - j.Wm / 2 - mo < 6) log.AppendLine("  !! under 6 mm of roof beyond the socket");
    if (j.kl < s.zr + 2 || j.kh > s.zt - 1.5) log.AppendLine("  !! key groove too close to the top or bottom of the socket");
    saddleViews = true;
    Finish(path, "lb_saddle_base", 0.15, 0.2, 0.35, imgDir, "*Isometric", 7);
    saddleViews = false;
  }
  static void BuildBail(string path, string imgDir) {
    if (!OpenOrNew(path)) return;
    sgn = 1; Sd s = SbL(); Sb j = SbJ(s);
    double dz = j.dz, X = s.xl + s.r, xin = s.xl - s.r, zTop = s.zc + s.r + dz, zGb = s.zc - s.r + dz, zLb = j.zPl + dz - 1, ch = p("sbBarCham");
    // the U as a flat plate 2r thick, true arcs at the corners, then the long edges chamfered to an octagon
    PY(new double[][] { D2(-X, zLb), D2(-X, zTop), D2(X, zTop), D2(X, zLb), D2(xin, zLb), D2(xin, zGb), D2(-xin, zGb), D2(-xin, zLb) }, -s.r, s.r, false, "bail");
    Fil(s.R + s.r, "outside corners", V(X, 0, zTop), V(-X, 0, zTop));
    Fil(s.R - s.r, "inside corners", V(xin, 0, zGb), V(-xin, 0, zGb));
    ChamC(ch, "bar chamfers outside", V(0, s.r, zTop), V(0, -s.r, zTop));
    ChamC(ch, "bar chamfers inside", V(0, s.r, zGb), V(0, -s.r, zGb));
    // square plinth and wedge tenon on each leg
    double tc = p("sbTipCham"), cc = p("sbCornerCut"), kd = p("sbKeyDepth"), hTip = j.Wm / 2 - (s.zt - j.zTip) * j.tn, hkl = j.Wm / 2 - (s.zt - j.kl) * j.tn;
    foreach (int e in new int[] { 1, -1 }) Tenon(s, j, e * s.xl, e > 0 ? " +x" : " -x");
    // lead-in on the two parallel faces of both tips (they meet the crush ribs first)
    foreach (int b in new int[] { 1, -1 })
      PX(new double[][] { D2(b * (s.r - tc - 0.5), j.zTip + dz - 0.5), D2(b * (s.r + 0.5), j.zTip + dz + tc + 0.5), D2(b * (s.r + 0.5), j.zTip + dz - 0.5) }, -X - 1, X + 1, true, b > 0 ? "tip lead +y" : "tip lead -y");

    double W = p("lampWeightN") + p("frameWeightN"), d2 = 2 * s.r, wall = 2.6;
    double Isq = Math.Pow(d2, 4) / 12, At = ch * ch / 2, Ioct = Isq - 4 * (ch * ch * ch * ch / 36 + At * Math.Pow(s.r - ch / 3, 2)), Zsolid = Ioct / s.r, Zshell = Zsolid * (1 - Math.Pow((d2 - 2 * wall) / d2, 4));
    log.AppendLine(String.Format("  bail: octagonal bar {0:F1} across the flats (flats {1:F1}, chamfers {2:F1}); {3:F1} over the legs, hand opening {4:F1} x {5:F1} above the roof as drawn ({6:F2} x {7:F2} in). PRINTS LYING ON ITS SIDE, no support.",
      d2, d2 - 2 * ch, ch, 2 * X, p("sdOpenL"), zGb - s.zt, p("sdOpenL") / 25.4, (zGb - s.zt) / 25.4));
    log.AppendLine(String.Format("  bail: top of the grip {0:F1} above the lid as drawn; corners R {1:F1} outside, R {2:F1} inside", zTop, s.R + s.r, s.R - s.r));
    log.AppendLine(String.Format("  tenons: {0:F1} wide tapering {1:F1} deg a side from {2:F1} above the roof, {3:F1} thick (parallel). No shoulder. Drawn {4:F1} above the CAD seat: tip {5:F1} above the recess ceiling, {6:F1} engaged, plinth top {7:F1} above the roof.",
      d2, p("sbTaperDeg"), p("sbTaperAbove") + dz - j.fat / j.tn, d2, dz, j.zTip + dz - s.zr, j.eng, j.zPl + dz - s.zt));
    log.AppendLine(String.Format("  tenons: each 0.1 of error on the width moves the seat {0:F2}; the tip reaches the recess ceiling only if the pair is {1:F2} looser on the width than one that seats as drawn. Across the channel: {2:F2} clear each side, less {3:F2} of crush rib.",
      0.1 / (2 * j.tn), (j.zTip + dz - s.zr) * 2 * j.tn, p("sbSockClrY"), p("sbRibH")));
    SeatLog(s, j);
    double hB = s.zc - s.zt, mBase = 0.6 * W * hB / 2, fw = d2 - 2 * cc, fB = mBase / (2.0 / 3 * j.eng), pk = 2 * fB / (j.eng / 2 * fw);
    log.AppendLine(String.Format("  carried face down, {0:F0} N: grip bar {1:F1} MPa (along the strands; shell only, 6 walls). Pull-out {2:F0} N a leg: on the epoxy keys alone {3:F2} MPa shear even seated 2 mm high (4 keys {5:F0} wide; grooves level as drawn, {4:F1} of overlap left at 2 mm high)",
      W, W * p("sdOpenL") / 4 / Zshell, W / 2, W / (4 * (p("sbKeyH") - 2) * fw), p("sbKeyH") - 2, fw));
    log.AppendLine(String.Format("  lifted with the lamp standing (pull along the bar): leg root {0:F1} MPa, now ALONG the strands; the wedge bears on the socket walls at {1:F1} MPa peak at rest, {2:F1} at 3 g (dry, before any glue)",
      mBase / Zshell, pk, 3 * pk));
    if (j.zTip + dz - s.zr < 0.5) log.AppendLine("  !! tenon tip within 0.5 of the recess ceiling as drawn");
    if (p("sbTipUp") + j.fat / j.tn + p("sbSeatTap") < 0.5) log.AppendLine("  !! tapped home, the tip is expected within 0.5 of the recess ceiling (or through it)");
    if (p("sbTaperAbove") + dz - j.fat / j.tn < 0.5) log.AppendLine("  !! the taper runs out into the bar less than 0.5 above the roof: contact is lost at the mouth of the socket");
    if (j.eng < 7) log.AppendLine("  !! under 7 mm of tenon engaged");
    if (s.R <= s.r + 2) log.AppendLine("  !! bend radius too tight for the bar");
    saddleViews = true;
    Finish(path, "lb_bail", 0.15, 0.2, 0.35, imgDir, "*Isometric", 7);
    saddleViews = false;
  }
  // Fit coupons for the taper joint: one socket in a small slab, one tenon on a short stub of leg. Same code as the real
  // parts, so what they do in the hand is what the handle will do. Print the slab ROOF FACE DOWN and the stub LYING ON
  // ITS SIDE, as the real parts print.
  // One M3 heat-set insert hole: axis along x, mouth on the plane x = xf, running toward -x. comp is added to every diameter.
  // Straight below, tapered over the top insTaperLen, a 45 deg chamfer on the mouth (which is on the bed).
  static void InsHole(double xf, double yc, double zc, double comp, string name) {
    double il = p("insTaperLen"), rb = (p("insHoleBotD") + comp) / 2, tn = Math.Tan(p("insTaperDeg") / 2 * Math.PI / 180), rt = rb + il * tn, mc = p("insMouthCham"), dp = p("pilotDepth");
    double[][] prof = { new double[] { xf + 1, rt - mc * tn + mc + 1 }, new double[] { xf - mc, rt - mc * tn }, new double[] { xf - il, rb }, new double[] { xf - dp, rb } };
    RevCutX(yc, zc, prof, name);
  }
  // Coupon for the insert hole: a small bar with three holes made by the same function as the cap's, mouths on the bed as in the
  // cap. The hole at the end with the cut-off corner is the catalogue hole; the next two are insTestStep and twice that bigger.
  static void BuildTestInsert(string path, string imgDir) {
    if (!OpenOrNew(path)) return;
    sgn = 1;
    double st = p("insTestStep"), H = p("pilotDepth") + 3, pit = 12, hy = pit + 7, hz = 6.5, cut = 4;
    PX(new double[][] { D2(-hy + cut, -hz), D2(hy, -hz), D2(hy, hz), D2(-hy, hz), D2(-hy, -hz + cut) }, -H, 0, false, "bar");
    // The insert as Robert measured it: barrel nb at the narrow end, widest knurled band kd, centred kc below the top of the
    // flange and kw wide. Cold, it goes in until the barrel meets the taper, or, if the barrel is free, until the widest band
    // meets the mouth. The reports are for a hole printed to size and for one closed in by 0.30 and by 0.46 on the diameter
    // (what the straight 4.3 hole of Nov 23 did at its mouth and at its bottom).
    double tl = p("insTaperLen"), tn = Math.Tan(p("insTaperDeg") / 2 * Math.PI / 180), nb = p("insNarrowD"), kd = p("insKnurlD"), kc = p("insKnurlC"), kw = p("insKnurlW");
    double band = p("insLen") - (kc + kw / 2);
    for (int i = 0; i < 3; i++) {
      double c = i * st, bot = p("insHoleBotD") + c, top = bot + 2 * tl * tn;
      InsHole(0, (i - 1) * pit, 0, c, "insert hole +" + c.ToString("F2"));
      string r = "";
      foreach (double k in new double[] { 0, 0.30, 0.46 }) {
        double inn = bot - k >= nb ? band : Math.Min(band, Math.Max(0, (top - k - nb) / (2 * tn)));
        double hk = (kc <= tl ? top - 2 * kc * tn : bot) - k;
        r += String.Format(" {0}: in {1:F1}, knurl bite {2:F2}, barrel {3:F2}.", k == 0 ? "To size" : "Printed " + k.ToString("F2") + " small", inn, kd - hk, nb - (bot - k));
      }
      log.AppendLine(String.Format("  hole {0} ({1}): {2:F2} at the mouth, straight {3:F2} below {4:F1} deep.{5}", i + 1, i == 0 ? "cut-corner end, the catalogue hole" : "+" + c.ToString("F2"), top, bot, tl, r));
    }
    log.AppendLine(String.Format("  insert coupon: {0:F0} x {1:F0} x {2:F0} tall as printed, the face with the three hole mouths on the bed. {3:F2} of plastic beside the biggest hole.",
      2 * hy, 2 * hz, H, hz - (p("insHoleBotD") + 2 * st) / 2 - tl * tn));
    log.AppendLine("  (bite and barrel are on the diameter; a negative barrel figure is clearance. Wanted: knurl bite 0.5 to 0.9, the insert in 2 to 3 cold.)");
    log.AppendLine("  WHAT TO DO: stand a cold insert, narrow end down, in each hole and see how far it drops in by its own weight. Then heat one into the hole it suits best.");
    Finish(path, "lb_test_insert", 0.15, 0.2, 0.35, imgDir, "*Isometric", 7);
  }
  static void BuildTestSocket(string path, string imgDir) {
    if (!OpenOrNew(path)) return;
    sgn = 1; Sd s = SbL(); Sb j = SbJ(s);
    double c = s.xl, hw = p("sbTestHalf");
    PZ(Rect(c - hw, -hw, c + hw, hw), s.zr, s.zt, false, "slab");
    Socket(s, j, c, "");
    Fil(3.0, "slab corners", V(c + hw, hw, s.zr + 3), V(c + hw, -hw, s.zr + 3), V(c - hw, hw, s.zr + 3), V(c - hw, -hw, s.zr + 3));
    ChamC(p("sbTopCham"), "roof face edge (on the bed)", V(c, hw, s.zt));
    log.AppendLine(String.Format("  socket coupon: {0:F0} square x {1:F1} thick, the roof-top face is the bed face. Socket {2:F2} at that face narrowing to {3:F2}, {4:F2} across, 4 crush ribs.", 2 * hw, s.zt - s.zr, j.Wm, j.Wm - 2 * (s.zt - s.zr) * j.tn, 2 * j.hy));
    Finish(path, "lb_test_socket", 0.15, 0.2, 0.35, imgDir, "*Isometric", 7);
  }
  static void BuildTestTenon(string path, string imgDir) {
    if (!OpenOrNew(path)) return;
    sgn = 1; Sd s = SbL(); Sb j = SbJ(s);
    double c = s.xl, dz = j.dz, zLb = j.zPl + dz - 1, zE = j.zPl + dz + p("sbTestStub"), ch = p("sbBarCham"), tc = p("sbTipCham"), zm = (zLb + zE) / 2;
    PY(Rect(c - s.r, zLb, c + s.r, zE), -s.r, s.r, false, "stub of leg");
    ChamE(ch, "bar chamfers", V(c + s.r, s.r, zm), V(c + s.r, -s.r, zm), V(c - s.r, s.r, zm), V(c - s.r, -s.r, zm));
    Tenon(s, j, c, "");
    foreach (int b in new int[] { 1, -1 })
      PX(new double[][] { D2(b * (s.r - tc - 0.5), j.zTip + dz - 0.5), D2(b * (s.r + 0.5), j.zTip + dz + tc + 0.5), D2(b * (s.r + 0.5), j.zTip + dz - 0.5) }, c - s.r - 1, c + s.r + 1, true, b > 0 ? "tip lead +y" : "tip lead -y");
    log.AppendLine(String.Format("  tenon coupon: the end of one bail leg with {0:F0} of octagonal bar on it. Drawn seat: plinth top {1:F1} above the roof face, tip {2:F1} short of the far face.", p("sbTestStub"), j.zPl + dz - s.zt, j.zTip + dz - s.zr));
    SeatLog(s, j);
    log.AppendLine(String.Format("  WHAT TO MEASURE: push the stub home dry, then tap it, and each time measure how far the tip is SHORT of the far face of the slab (or stands out of it). Drawn {0:F1} short. Fine from 0.5 to {1:F1} short. Each 0.57 mm is 0.1 on the width.", j.zTip + dz - s.zr, j.zTip + dz - s.zr + 2.5));
    Finish(path, "lb_test_tenon", 0.15, 0.2, 0.35, imgDir, "*Isometric", 7);
  }
  // stand-in for the middle of the driver channel: lid, wall, the four insert flanges (no washers since Nov 28),
  // and one block for the hanger plate and its hardware. For the clash check only.
  static void BuildChanMock(string path, string imgDir) {
    if (!OpenOrNew(path)) return;
    sgn = 1; Sd s = SdL();
    double ext = 130, fd = p("insFlangeD"), jy = s.hl - p("sdJunkIn"), jx = p("sdJunkLen") / 2;
    PX(Rect(-s.hl, -p("sdSkirtH"), s.hl, 0), -ext, ext, false, "lid");
    PX(Rect(-s.hw, -p("sdWallDown"), s.hw, -p("sdSkirtH")), -ext, ext, false, "channel wall");
    PZ(Rect(-jx, -jy, jx, jy), 0, p("sdJunkH"), false, "hanger plate and hardware");
    double[][] at = new double[][] { new double[] { s.xs, s.zi, fd }, new double[] { -s.xs, s.zi, fd } };
    CY(at, s.hw - 1, s.hf, false, "insert flanges +y");
    CY(at, -s.hf, -s.hw + 1, false, "insert flanges -y");
    log.AppendLine(String.Format("  channel mock: lid {0:F2} wide, skirt {1:F1} (est.), wall {2:F2} wide, flange faces {3:F2} apart, no washers", 2 * s.hl, p("sdSkirtH"), 2 * s.hw, 2 * s.hf));
    Finish(path, "lb_mock_channel", 0.75, 0.75, 0.75, imgDir, "*Isometric", 7);
  }

  // ---------------------------------------------------------------- fit gauge
  // A stepped bar to try in the channel slot, and four notches to try on the diffuser edge.
  // Steps get narrower away from the handle. Notches: the pair on the +y edge (the edge with the
  // small mark hole) are slot0 and slot0+d, mark end first; the pair on the -y edge continue.
  static void BuildGauge(string path, string imgDir) {
    if (!OpenOrNew(path)) return;
    double h = p("gaugeH"), sl = p("gaugeStepLen"), w0 = p("gaugeStepW0"), dw = p("gaugeStepDW"), hl = p("gaugeHandleLen"), hw = p("gaugeHandleW");
    int n = (int)p("gaugeSteps");
    List<double[]> up = new List<double[]>(), dn = new List<double[]>();
    up.Add(new double[] { -hl, hw / 2 }); up.Add(new double[] { 0, hw / 2 });
    dn.Add(new double[] { -hl, -hw / 2 }); dn.Add(new double[] { 0, -hw / 2 });
    for (int i = 0; i < n; i++) {
      double w = w0 - i * dw;
      up.Add(new double[] { i * sl, w / 2 }); up.Add(new double[] { (i + 1) * sl, w / 2 });
      dn.Add(new double[] { i * sl, -w / 2 }); dn.Add(new double[] { (i + 1) * sl, -w / 2 });
      log.AppendLine(String.Format("  step {0}: x {1:F0}..{2:F0}  width {3:F2}", i + 1, i * sl, (i + 1) * sl, w));
    }
    dn.Reverse(); up.AddRange(dn);
    Prism(up.ToArray(), 0, h, false, "gauge body");
    double s0 = p("gaugeSlot0"), sd = p("gaugeSlotD"), dep = p("gaugeSlotDepth");
    double[] xs = { -hl * 0.72, -hl * 0.28 };
    for (int k = 0; k < 4; k++) {
      double sw_ = s0 + k * sd, xc = xs[k % 2]; int side = k < 2 ? 1 : -1;
      double ya = side * (hw / 2 - dep), yb = side * (hw / 2 + 1);
      Prism(Rect(xc - sw_ / 2, Math.Min(ya, yb), xc + sw_ / 2, Math.Max(ya, yb)), -1, h + 1, true, "notch " + sw_.ToString("F1"));
      log.AppendLine(String.Format("  notch {0:F1}: x {1:F1}, {2} edge", sw_, xc, side > 0 ? "+y (marked)" : "-y"));
    }
    if (hw - 2 * dep < 6) log.AppendLine("  !! handle web between notches is under 6 mm");
    Cyls(new double[][] { new double[] { -hl + 3.0, hw / 2 - 3.0, 2.0 } }, -1, h + 1, true, "mark hole");
    Finish(path, "lb_fit_gauge", 0.15, 0.2, 0.35, imgDir, "*Isometric", 7);
  }

  static void ExportPrint(string dir, string tag, string[] parts) {
    int e = 0, w = 0;
    int oldQ = sw.GetUserPreferenceIntegerValue((int)swUserPreferenceIntegerValue_e.swSTLQuality);
    bool oldT = sw.GetUserPreferenceToggle((int)swUserPreferenceToggle_e.swSTLDontTranslateToPositive);
    sw.SetUserPreferenceIntegerValue((int)swUserPreferenceIntegerValue_e.swSTLQuality, (int)swSTLQuality_e.swSTLQuality_Fine);
    sw.SetUserPreferenceToggle((int)swUserPreferenceToggle_e.swSTLDontTranslateToPositive, true);
    foreach (string n0 in parts) {
      // "name=part": the print file lb_<name>_<tag>.STL comes from lb_<part>.SLDPRT (the one top bracket is built as
      // lb_bracket_A and lb_bracket_B for the assembly, and they are the same part)
      int q = n0.IndexOf('='); string n = q > 0 ? n0.Substring(0, q) : n0, src = q > 0 ? n0.Substring(q + 1) : n0;
      ModelDoc2 d = (ModelDoc2)sw.OpenDoc6(dir + "\\lb_" + src + ".SLDPRT", (int)swDocumentTypes_e.swDocPART, (int)swOpenDocOptions_e.swOpenDocOptions_Silent, "", ref e, ref w);
      if (d == null) { log.AppendLine("!! could not open " + n); continue; }
      d = (ModelDoc2)sw.ActivateDoc3(d.GetTitle(), false, (int)swRebuildOnActivation_e.swDontRebuildActiveDoc, ref e);
      string stl = dir + "\\stl\\lb_" + n + "_" + tag + ".STL";
      bool ok = d.Extension.SaveAs(stl, 0, (int)swSaveAsOptions_e.swSaveAsOptions_Silent | (int)swSaveAsOptions_e.swSaveAsOptions_Copy, null, ref e, ref w);
      log.AppendLine(n + ": STL " + ok + "  " + stl);
    }
    sw.SetUserPreferenceIntegerValue((int)swUserPreferenceIntegerValue_e.swSTLQuality, oldQ);
    sw.SetUserPreferenceToggle((int)swUserPreferenceToggle_e.swSTLDontTranslateToPositive, oldT);
  }

  // One SolidWorks, possibly several scripts at once (two Claude sessions, or a build and a close). They share the
  // active document, the selection and the user preferences, so only one may run at a time. A named mutex does it:
  // Windows frees it if this process dies, so it cannot go stale. Every project's scripts use the same name.
  public static string Run(string dir, string what, string imgDir, string stlTag, string stlParts, string[] keys, double[] vals, int lockWaitS) {
    System.Threading.Mutex mx = new System.Threading.Mutex(false, "Claude_SolidWorks_build");
    DateTime t0 = DateTime.Now; bool got = false;
    try { got = mx.WaitOne(TimeSpan.FromSeconds(lockWaitS)); } catch (System.Threading.AbandonedMutexException) { got = true; }
    if (!got) return "!! another script held the SolidWorks build lock for " + lockWaitS + " s. Nothing was touched. Run again when it has finished.";
    try {
      double w = (DateTime.Now - t0).TotalSeconds;
      string r = Run2(dir, what, imgDir, stlTag, stlParts, keys, vals);
      return (w > 1 ? String.Format("  waited {0:F0} s for the SolidWorks build lock (another script was running)" + System.Environment.NewLine, w) : "") + r;
    } finally { mx.ReleaseMutex(); }
  }
  static string Run2(string dir, string what, string imgDir, string stlTag, string stlParts, string[] keys, double[] vals) {
    P = new Dictionary<string, double>(); PKeys = new List<string>(keys);
    for (int i = 0; i < keys.Length; i++) P[keys[i]] = vals[i];
    try { sw = (SldWorks)Marshal.GetActiveObject("SldWorks.Application"); }
    catch (Exception) { return "SolidWorks is not running. Start it and run again."; }
    try {
      if (what == "gauge") BuildGauge(dir + SEP + "lb_fit_gauge.SLDPRT", imgDir);
      if (what == "blockA") { sgn = 1; BuildBlock(dir + SEP + "lb_corner_block_A.SLDPRT", imgDir, "lb_corner_block_A"); }
      if (what == "blockB") { sgn = -1; BuildBlock(dir + SEP + "lb_corner_block_B.SLDPRT", imgDir, "lb_corner_block_B"); }
      if (what == "bracketA") { sgn = 1; BuildBracket(dir + SEP + "lb_bracket_A.SLDPRT", imgDir, "lb_bracket_A"); }
      if (what == "bracketB") { sgn = -1; BuildBracket(dir + SEP + "lb_bracket_B.SLDPRT", imgDir, "lb_bracket_B"); }
      if (what == "footA") { sgn = 1; footMode = true; BuildBracket(dir + SEP + "lb_foot_A.SLDPRT", imgDir, "lb_foot_A"); }
      if (what == "footB") { sgn = -1; footMode = true; BuildBracket(dir + SEP + "lb_foot_B.SLDPRT", imgDir, "lb_foot_B"); }
      if (what == "spacer") BuildSpacer(dir + SEP + "lb_spacer.SLDPRT", imgDir);
      if (what == "housing") BuildHousing(dir + SEP + "lb_housing.SLDPRT", imgDir);
      if (what == "diffuser") BuildDiffuser(dir + SEP + "lb_diffuser.SLDPRT", imgDir);
      if (what == "chanSide") BuildChannel(dir + SEP + "lb_channel_side.SLDPRT", imgDir, true);
      if (what == "chanEnd") BuildChannel(dir + SEP + "lb_channel_end.SLDPRT", imgDir, false);
      if (what == "assembly") BuildAssembly(dir, imgDir);
      if (what == "views") AssemblyViews(dir, imgDir);
      if (what == "handleA") { sgn = 1; BuildHandle(dir + SEP + "lb_handle_A.SLDPRT", imgDir, "lb_handle_A"); }
      if (what == "handleB") { sgn = -1; BuildHandle(dir + SEP + "lb_handle_B.SLDPRT", imgDir, "lb_handle_B"); }
      if (what == "bar") BuildBar(dir + SEP + "lb_handle_bar.SLDPRT", imgDir);
      if (what == "saddle") BuildSaddle(dir + SEP + "lb_saddle_handle.SLDPRT", imgDir);
      if (what == "saddleBase") BuildSaddleBase(dir + SEP + "lb_saddle_base.SLDPRT", imgDir);
      if (what == "bail") BuildBail(dir + SEP + "lb_bail.SLDPRT", imgDir);
      if (what == "testSocket") BuildTestSocket(dir + SEP + "lb_test_socket.SLDPRT", imgDir);
      if (what == "testTenon") BuildTestTenon(dir + SEP + "lb_test_tenon.SLDPRT", imgDir);
      if (what == "testInsert") BuildTestInsert(dir + SEP + "lb_test_insert.SLDPRT", imgDir);
      if (what == "chanMock") BuildChanMock(dir + SEP + "lb_mock_channel.SLDPRT", imgDir);
      if (what == "mock") BuildMock(dir + SEP + "lb_mock_corner.SLDPRT", imgDir);
      if (what == "stl") ExportPrint(dir, stlTag, stlParts.Split(','));
    } catch (Exception ex) { log.AppendLine("!! stopped: " + ex.Message + "\n" + ex.StackTrace); }
    return log.ToString();
  }
}
'@

$params = Get-Content (Join-Path $here "lightbox_params.json") -Raw | ConvertFrom-Json
$keys = @(); $vals = @()
foreach ($prop in $params.PSObject.Properties) { $keys += $prop.Name; $vals += [double]$prop.Value }
Add-Type -TypeDefinition $code -ReferencedAssemblies $refs
foreach ($r in $refs) { [Reflection.Assembly]::LoadFrom($r) | Out-Null }
[Gen]::ViewSpec = $Views
[Gen]::Run($outDir, $What, $ImgDir, $StlTag, $StlParts, [string[]]$keys, [double[]]$vals, $LockWaitS)
