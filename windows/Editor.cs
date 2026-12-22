using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace Suixinjie
{
    internal sealed class Editor : Form
    {
        private sealed class BoxDrag
        {
            public Rectangle Original { get; }
            public Point Grip { get; }
            public int? MarkIndex { get; }

            public BoxDrag(Rectangle original, Point grip, int? markIndex = null)
            {
                Original = original;
                Grip = grip;
                MarkIndex = markIndex;
            }
        }

        private static readonly string[] ToolNames = { "矩形", "椭圆", "箭头", "画笔", "马赛克", "文字", "表情" };
        private static readonly string[] ToolIcons = { "□", "◯", "↗", "✎", "▦", "文字", "☺" };
        private static readonly Color[] Colors =
        {
            Color.FromArgb(255, 61, 64), Color.DarkOrange, Color.Gold, Color.MediumSeaGreen,
            Color.CornflowerBlue, Color.White, Color.Black
        };
        private static readonly string[] ColorNames = { "红色", "橙色", "黄色", "绿色", "蓝色", "白色", "黑色" };
        private static readonly string[] Stamps = { "✓", "✕", "★", "☺", "♥", "!" };
        private static readonly Color Surface = Color.FromArgb(26, 33, 43);
        private static readonly Color Secondary = Color.FromArgb(56, 71, 89);
        private static readonly Color Active = Color.FromArgb(56, 85, 126);
        private static readonly Color Primary = Color.FromArgb(128, 199, 255);
        private static readonly Color Accent = Color.FromArgb(54, 117, 204);
        private const int ButtonSize = 44;

        private readonly Bitmap snapshot;
        private readonly CaptureMode mode;
        private readonly List<Mark> marks = new List<Mark>();
        private readonly Stack<(Action Apply, Action Reverse)> edits = new Stack<(Action, Action)>();
        private readonly Stack<(Action Apply, Action Reverse)> undone = new Stack<(Action, Action)>();
        private readonly List<Point> stroke = new List<Point>();
        private readonly FlowLayoutPanel toolbar, toolsRow, drawingRow, footerRow, optionsRow, colorRow, stampRow, sizeRow;
        private readonly ToolTip tips = new ToolTip { InitialDelay = 300 };
        private readonly Button[] toolButtons = new Button[ToolNames.Length];
        private readonly Button[] colorButtons = new Button[Colors.Length];
        private readonly Button[] stampButtons = new Button[Stamps.Length];
        private readonly Button[] sizeButtons = new Button[3];
        private readonly Button undoButton, redoButton;
        private readonly Font iconFont, labelFont;
        private readonly float scale;
        private Rectangle selection;
        private Point? origin;
        private Point end;
        private bool square;
        private Tool tool;
        private int colorIndex, stampIndex, sizeIndex = 1;
        private Bitmap mosaic;
        private int? selectedRectangle;
        private BoxDrag boxDrag;
        private Rectangle adjustedBox;
        private TextBox textBox;
        private Font editingFont;
        private int? editingTextIndex;

        public Editor(Bitmap snapshot, Rectangle display, CaptureMode mode)
        {
            this.snapshot = snapshot;
            this.mode = mode;
            selection = mode == CaptureMode.FullScreen ? new Rectangle(Point.Empty, snapshot.Size) : Rectangle.Empty;
            Text = "随心截编辑";
            FormBorderStyle = FormBorderStyle.None;
            AutoScaleMode = AutoScaleMode.None;
            StartPosition = FormStartPosition.Manual;
            ShowInTaskbar = false;
            TopMost = true;
            Bounds = display;
            DoubleBuffered = true;
            SetStyle(ControlStyles.Opaque, true);
            using (var graphics = CreateGraphics()) scale = Math.Max(1, graphics.DpiX / 96);
            iconFont = new Font("Segoe UI Symbol", Pixels(20), GraphicsUnit.Pixel);
            labelFont = new Font(SystemFonts.MessageBoxFont.FontFamily, Pixels(15), FontStyle.Bold, GraphicsUnit.Pixel);

            toolbar = Row(FlowDirection.TopDown);
            toolbar.Padding = new Padding(Pixels(10));
            toolbar.BackColor = Surface;
            toolbar.BorderStyle = BorderStyle.FixedSingle;
            toolsRow = Row();
            drawingRow = Row();
            var shapes = Row();
            var otherTools = Row();
            var history = Row();
            footerRow = Row();
            optionsRow = Row();
            colorRow = Row();
            stampRow = Row();
            sizeRow = Row();
            var output = Row();
            toolsRow.Margin = new Padding(0, 0, 0, Pixels(5));
            history.Margin = new Padding(Pixels(8), 0, 0, 0);
            output.Margin = new Padding(Pixels(8), 0, 0, 0);

            for (int i = 0; i < toolButtons.Length; i++)
            {
                var selected = (Tool)i;
                var group = i <= (int)Tool.Arrow ? shapes : otherTools;
                toolButtons[i] = AddButton(group, ToolIcons[i], ToolNames[i], () =>
                {
                    FinishText();
                    var area = selectedRectangle is int index ? marks[index].Bounds : selection;
                    selectedRectangle = null;
                    tool = selected;
                    UpdateToolbar();
                    Cursor = tool == Tool.Text ? Cursors.IBeam : Cursors.Cross;
                    if (tool == Tool.Text)
                    {
                        int x = area.Left + Math.Max(Pixels(8), (area.Width - Pixels(240)) / 2);
                        StartText(new Point(x, area.Top + area.Height / 2 - Pixels(10)), null);
                    }
                }, selected == Tool.Text ? 76 : ButtonSize, label: selected == Tool.Text);
            }
            drawingRow.Controls.AddRange(new Control[] { shapes, otherTools });
            toolsRow.Controls.AddRange(new Control[] { drawingRow, history });
            undoButton = AddButton(history, "↶", "撤销（Ctrl+Z）", Undo);
            redoButton = AddButton(history, "↷", "重做（Ctrl+Y）", Redo);
            if (mode == CaptureMode.Region) AddButton(history, "⌗", "重选", ResetSelection);
            AddButton(history, "×", "取消（Esc）", Close);
            AddOutputButton(output, save: true);
            AddOutputButton(output, save: false);

            for (int i = 0; i < colorButtons.Length; i++)
            {
                var index = i;
                colorButtons[i] = AddButton(colorRow, "●", ColorNames[i], () =>
                {
                    colorIndex = index;
                    UpdateTextStyle();
                }, 36, height: 36);
                colorButtons[i].ForeColor = Colors[i];
            }
            for (int i = 0; i < stampButtons.Length; i++)
            {
                var index = i;
                stampButtons[i] = AddButton(stampRow, Stamps[i], "表情 " + Stamps[i], () =>
                {
                    stampIndex = index;
                    UpdateToolbar();
                }, 36, height: 36);
            }
            for (int i = 0; i < sizeButtons.Length; i++)
            {
                var index = i;
                var label = new[] { "小", "中", "大" }[i];
                sizeButtons[i] = AddButton(sizeRow, label, label + "尺寸", () =>
                {
                    sizeIndex = index;
                    UpdateTextStyle();
                }, 36, label: true, height: 36);
            }
            optionsRow.Controls.AddRange(new Control[] { colorRow, stampRow, sizeRow });
            footerRow.Controls.AddRange(new Control[] { optionsRow, output });
            toolbar.Controls.AddRange(new Control[] { toolsRow, footerRow });
            Controls.Add(toolbar);
            Cursor = Cursors.Cross;
            UpdateToolbar();
        }

        private int Pixels(int logical) => (int)Math.Round(logical * scale);

        private void AddOutputButton(Control parent, bool save)
        {
            var button = AddButton(parent, save ? "保存到本地…" : "复制到剪贴板",
                                   save ? "保存到本地（Ctrl+S）" : "复制到剪贴板（Enter）",
                                   () => Complete(save), save ? 124 : 136, label: true);
            if (!save) button.Margin = new Padding(Pixels(8), Pixels(2), Pixels(2), Pixels(2));
            button.BackColor = save ? Color.FromArgb(45, 52, 61) : Primary;
            button.ForeColor = save ? Color.White : Color.FromArgb(10, 36, 61);
            button.FlatAppearance.MouseOverBackColor = save ? Secondary : Color.FromArgb(159, 214, 255);
            button.FlatAppearance.MouseDownBackColor = save ? Active : Color.FromArgb(99, 176, 238);
            button.Cursor = Cursors.Hand;
            using var outline = new GraphicsPath();
            int d = Pixels(18), right = button.Width - d, bottom = button.Height - d;
            outline.AddArc(0, 0, d, d, 180, 90);
            outline.AddArc(right, 0, d, d, 270, 90);
            outline.AddArc(right, bottom, d, d, 0, 90);
            outline.AddArc(0, bottom, d, d, 90, 90);
            outline.CloseFigure();
            button.Region = new Region(outline);
            button.Padding = new Padding(Pixels(22), 0, 0, 0);
            button.Paint += (sender, args) =>
            {
                var g = args.Graphics;
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.ScaleTransform(scale, scale);
                g.TranslateTransform(12, 14);
                using var pen = new Pen(button.ForeColor, 1.5f) { LineJoin = LineJoin.Round, StartCap = LineCap.Round, EndCap = LineCap.Round };
                if (save)
                {
                    g.DrawLine(pen, 8, 0, 8, 12);
                    g.DrawLines(pen, new[] { new Point(3, 7), new Point(8, 12), new Point(13, 7) });
                    g.DrawLine(pen, 2, 15, 14, 15);
                }
                else
                {
                    g.DrawRectangle(pen, 1, 4, 10, 12);
                    g.DrawLines(pen, new[] { new Point(5, 3), new Point(5, 0), new Point(15, 0),
                                             new Point(15, 12), new Point(12, 12) });
                }
            };
        }

        private static FlowLayoutPanel Row(FlowDirection direction = FlowDirection.LeftToRight) =>
            new FlowLayoutPanel
            {
                AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, FlowDirection = direction,
                WrapContents = false, Margin = Padding.Empty
            };

        private Button AddButton(Control parent, string text, string name, Action action, int width = ButtonSize,
                                 bool label = false, int height = ButtonSize)
        {
            var button = new Button
            {
                Text = text, AccessibleName = name, TabStop = false, UseVisualStyleBackColor = false,
                FlatStyle = FlatStyle.Flat, ForeColor = Color.WhiteSmoke, BackColor = Surface,
                Font = label ? labelFont : iconFont, UseCompatibleTextRendering = false,
                Size = new Size(Pixels(width), Pixels(height)), Margin = new Padding(Pixels(2)),
                Cursor = Cursors.Default
            };
            button.FlatAppearance.BorderSize = 0;
            button.FlatAppearance.MouseOverBackColor = Active;
            button.Click += (sender, args) => action();
            tips.SetToolTip(button, name);
            parent.Controls.Add(button);
            return button;
        }

        private void UpdateToolbar()
        {
            bool visible = !selection.IsEmpty;
            colorRow.Visible = tool != Tool.Mosaic && tool != Tool.Stamp;
            stampRow.Visible = tool == Tool.Stamp;
            for (int i = 0; i < toolButtons.Length; i++) toolButtons[i].BackColor = (int)tool == i ? Active : Surface;
            for (int i = 0; i < colorButtons.Length; i++)
                colorButtons[i].BackColor = colorIndex == i ? Active : i == Colors.Length - 1 ? Secondary : Surface;
            for (int i = 0; i < stampButtons.Length; i++) stampButtons[i].BackColor = stampIndex == i ? Active : Surface;
            for (int i = 0; i < sizeButtons.Length; i++) sizeButtons[i].BackColor = sizeIndex == i ? Active : Surface;
            undoButton.Enabled = edits.Count > 0;
            redoButton.Enabled = undone.Count > 0;
            toolbar.Visible = visible;
            if (visible)
            {
                int margin = Pixels(8);
                int available = Math.Max(1, ClientSize.Width - toolbar.Padding.Horizontal - 2 * margin - 2);
                foreach (var row in new[] { drawingRow, optionsRow, toolsRow, footerRow })
                {
                    row.MaximumSize = new Size(available, 0);
                    row.WrapContents = true;
                    row.PerformLayout();
                }
                toolbar.PerformLayout();
                int width = toolbar.Width, height = toolbar.Height;
                int x = Math.Max(0, Math.Min(selection.Right - width, ClientSize.Width - width - margin));
                int below = selection.Bottom + margin, above = selection.Top - height - margin;
                int y;
                if (below + height <= ClientSize.Height) y = below;
                else if (above >= margin) y = above;
                else if (mode == CaptureMode.Region && selection.Height >= height + 2 * margin) y = selection.Bottom - height - margin;
                else y = Math.Max(0, ClientSize.Height - height - margin);
                toolbar.Location = new Point(x, y);
                toolbar.BringToFront();
                PositionTextEditor();
            }
            Invalidate();
        }

        protected override void OnShown(EventArgs args)
        {
            base.OnShown(args);
            UpdateToolbar();
            Activate();
        }

        protected override void OnPaint(PaintEventArgs args)
        {
            var graphics = args.Graphics;
            graphics.DrawImageUnscaled(snapshot, Point.Empty);
            Rectangle region = boxDrag != null && boxDrag.MarkIndex == null ? adjustedBox : selection;
            if (region.IsEmpty && origin.HasValue) region = DragRectangle(origin.Value, end, false);
            if (mode == CaptureMode.Region)
            {
                using var shade = new SolidBrush(Color.FromArgb(110, Color.Black));
                using var outside = new Region(ClientRectangle);
                if (!region.IsEmpty) outside.Exclude(region);
                graphics.FillRegion(shade, outside);
            }
            if (region.IsEmpty) return;
            var restore = graphics.Save();
            graphics.SetClip(region, CombineMode.Intersect);
            graphics.SmoothingMode = SmoothingMode.AntiAlias;
            for (int i = 0; i < marks.Count; i++)
            {
                if (i == editingTextIndex) continue;
                var mark = boxDrag?.MarkIndex == i ? marks[i].WithBounds(adjustedBox) : marks[i];
                mark.Draw(graphics, mosaic, snapshot.Size);
            }
            Draft()?.Draw(graphics, mosaic, snapshot.Size);
            if (selectedRectangle is int selected)
            {
                var mark = marks[selected];
                DrawHandles(graphics, boxDrag?.MarkIndex == selected ? adjustedBox : mark.Bounds, mark.Ink);
            }
            graphics.Restore(restore);
            if (mode == CaptureMode.Region)
            {
                using var border = new Pen(Accent, 2);
                graphics.DrawRectangle(border, region);
                if (!selection.IsEmpty) DrawHandles(graphics, region, Accent);
            }
        }

        private void DrawHandles(Graphics graphics, Rectangle rect, Color tint)
        {
            int radius = Pixels(3), midX = rect.Left + rect.Width / 2, midY = rect.Top + rect.Height / 2;
            using var border = new Pen(tint);
            foreach (int x in new[] { rect.Left, midX, rect.Right })
                foreach (int y in new[] { rect.Top, midY, rect.Bottom })
                {
                    if (x == midX && y == midY) continue;
                    graphics.FillRectangle(Brushes.White, x - radius, y - radius, radius * 2, radius * 2);
                    graphics.DrawRectangle(border, x - radius, y - radius, radius * 2, radius * 2);
                }
        }

        protected override void OnMouseDown(MouseEventArgs args)
        {
            base.OnMouseDown(args);
            if (args.Button != MouseButtons.Left) return;
            FinishText();
            if (!selection.IsEmpty)
            {
                boxDrag = BoxAdjustment(args.Location);
                if (boxDrag != null)
                {
                    selectedRectangle = boxDrag.MarkIndex;
                    adjustedBox = boxDrag.Original;
                    origin = args.Location;
                    Capture = true;
                    Invalidate();
                    return;
                }
                if (!selection.Contains(args.Location)) return;
                selectedRectangle = null;
                if (tool == Tool.Text) { StartText(args.Location, TextAt(args.Location)); return; }
                if (tool == Tool.Stamp) { AddMark(new Mark(tool, new[] { args.Location }, Colors[colorIndex], sizeIndex, Stamps[stampIndex])); return; }
                if (tool == Tool.Mosaic && mosaic == null)
                {
                    try { mosaic = CaptureImage.Pixelate(snapshot); }
                    catch (Exception error) { ShowError(error); return; }
                }
                if (IsStroke) stroke.Add(args.Location);
            }
            origin = end = args.Location;
            square = false;
            Capture = true;
            Invalidate();
        }

        protected override void OnMouseMove(MouseEventArgs args)
        {
            base.OnMouseMove(args);
            if (origin.HasValue) Track(args.Location);
            var adjustment = boxDrag ?? (origin.HasValue ? null : BoxAdjustment(args.Location));
            var grip = adjustment?.Grip;
            if (grip == null) Cursor = !selection.IsEmpty && tool == Tool.Text ? Cursors.IBeam : Cursors.Cross;
            else if (grip.Value.IsEmpty) Cursor = Cursors.SizeAll;
            else if (grip.Value.X == 0) Cursor = Cursors.SizeNS;
            else if (grip.Value.Y == 0) Cursor = Cursors.SizeWE;
            else Cursor = grip.Value.X == grip.Value.Y ? Cursors.SizeNWSE : Cursors.SizeNESW;
        }

        protected override void OnMouseUp(MouseEventArgs args)
        {
            base.OnMouseUp(args);
            if (args.Button != MouseButtons.Left || !origin.HasValue) return;
            Track(args.Location);
            if (boxDrag != null)
            {
                var drag = boxDrag;
                var area = adjustedBox;
                boxDrag = null;
                origin = null;
                Capture = false;
                if (area != drag.Original)
                {
                    if (drag.MarkIndex is int index) ReplaceMark(index, marks[index].WithBounds(area));
                    else Record(() => selection = area, () => selection = drag.Original);
                }
                Invalidate();
                return;
            }
            if (selection.IsEmpty)
            {
                var area = DragRectangle(origin.Value, end, false);
                if (area.Width >= 4 && area.Height >= 4) selection = area;
            }
            else if (Draft() is Mark annotation)
            {
                if (annotation.Tool == Tool.Rectangle) selectedRectangle = marks.Count;
                AddMark(annotation);
            }
            origin = null;
            stroke.Clear();
            Capture = false;
            UpdateToolbar();
        }

        protected override void OnMouseCaptureChanged(EventArgs args)
        {
            base.OnMouseCaptureChanged(args);
            if (Capture || !origin.HasValue) return;
            origin = null;
            boxDrag = null;
            stroke.Clear();
            Invalidate();
        }

        private bool IsStroke => tool == Tool.Pen || tool == Tool.Mosaic;

        private void Track(Point location)
        {
            if (boxDrag != null)
            {
                var original = boxDrag.Original;
                var grip = boxDrag.Grip;
                var limit = boxDrag.MarkIndex == null ? ClientRectangle : Rectangle.Union(selection, original);
                int dx = location.X - origin.Value.X, dy = location.Y - origin.Value.Y;
                if (grip.IsEmpty)
                {
                    int x = Math.Max(limit.Left, Math.Min(original.Left + dx, limit.Right - original.Width));
                    int y = Math.Max(limit.Top, Math.Min(original.Top + dy, limit.Bottom - original.Height));
                    adjustedBox = new Rectangle(x, y, original.Width, original.Height);
                }
                else
                {
                    int width = Math.Min(Pixels(8), original.Width), height = Math.Min(Pixels(8), original.Height);
                    int left = grip.X < 0 ? Math.Max(limit.Left, Math.Min(original.Left + dx, original.Right - width)) : original.Left;
                    int right = grip.X > 0 ? Math.Min(limit.Right, Math.Max(original.Right + dx, original.Left + width)) : original.Right;
                    int top = grip.Y < 0 ? Math.Max(limit.Top, Math.Min(original.Top + dy, original.Bottom - height)) : original.Top;
                    int bottom = grip.Y > 0 ? Math.Min(limit.Bottom, Math.Max(original.Bottom + dy, original.Top + height)) : original.Bottom;
                    adjustedBox = Rectangle.FromLTRB(left, top, right, bottom);
                }
                Invalidate();
                return;
            }
            var rect = selection.IsEmpty ? ClientRectangle : selection;
            end = new Point(Math.Max(rect.Left, Math.Min(rect.Right, location.X)),
                            Math.Max(rect.Top, Math.Min(rect.Bottom, location.Y)));
            square = (ModifierKeys & Keys.Shift) != 0;
            if (!selection.IsEmpty && IsStroke && stroke[stroke.Count - 1] != end) stroke.Add(end);
            Invalidate();
        }

        private BoxDrag BoxAdjustment(Point point)
        {
            if (selection.IsEmpty) return null;
            if (mode == CaptureMode.Region && GripAt(point, selection) is Point cropGrip)
                return new BoxDrag(selection, cropGrip);
            if (tool != Tool.Rectangle || !selection.Contains(point)) return null;
            if (selectedRectangle is int selected)
            {
                var rect = marks[selected].Bounds;
                if (GripAt(point, rect) is Point edge) return new BoxDrag(rect, edge, selected);
                if (rect.Contains(point)) return new BoxDrag(rect, Point.Empty, selected);
            }
            for (int i = marks.Count - 1; i >= 0; i--)
            {
                var mark = marks[i];
                if (mark.Tool == Tool.Rectangle && GripAt(point, mark.Bounds) is Point edge)
                    return new BoxDrag(mark.Bounds, edge, i);
            }
            return null;
        }

        private Point? GripAt(Point point, Rectangle rect)
        {
            int tolerance = Pixels(6);
            if (!Rectangle.Inflate(rect, tolerance + 1, tolerance + 1).Contains(point)) return null;
            int dx = Math.Min(Math.Abs(point.X - rect.Left), Math.Abs(point.X - rect.Right));
            int dy = Math.Min(Math.Abs(point.Y - rect.Top), Math.Abs(point.Y - rect.Bottom));
            int x = dx <= tolerance ? (point.X < rect.Left + rect.Width / 2f ? -1 : 1) : 0;
            int y = dy <= tolerance ? (point.Y < rect.Top + rect.Height / 2f ? -1 : 1) : 0;
            return x == 0 && y == 0 ? (Point?)null : new Point(x, y);
        }

        private Mark Draft()
        {
            if (boxDrag != null || selection.IsEmpty || !origin.HasValue) return null;
            var start = origin.Value;
            if (IsStroke) return new Mark(tool, stroke.ToArray(), Colors[colorIndex], sizeIndex);
            if (tool == Tool.Arrow)
                return Math.Abs(end.X - start.X) + Math.Abs(end.Y - start.Y) >= 3
                    ? new Mark(tool, new[] { start, end }, Colors[colorIndex], sizeIndex) : null;
            if (tool != Tool.Rectangle && tool != Tool.Ellipse) return null;
            var area = DragRectangle(start, end, square);
            return area.Width >= 3 && area.Height >= 3
                ? new Mark(tool, null, Colors[colorIndex], sizeIndex, bounds: area) : null;
        }

        internal static Rectangle DragRectangle(Point start, Point end, bool square)
        {
            int width = Math.Abs(end.X - start.X), height = Math.Abs(end.Y - start.Y);
            if (square) width = height = Math.Min(width, height);
            return new Rectangle(end.X < start.X ? start.X - width : start.X,
                                 end.Y < start.Y ? start.Y - height : start.Y, width, height);
        }

        protected override bool ProcessCmdKey(ref Message message, Keys keyData)
        {
            if (textBox != null)
            {
                if (keyData == Keys.Escape || keyData == Keys.Enter)
                {
                    FinishText(commit: keyData == Keys.Enter);
                    return true;
                }
                if (textBox.Focused && keyData != (Keys.Control | Keys.S)) return base.ProcessCmdKey(ref message, keyData);
            }
            switch (keyData)
            {
                case Keys.Escape: Close(); return true;
                case Keys.Enter: Complete(false); return true;
                case Keys.Control | Keys.Z: Undo(); return true;
                case Keys.Control | Keys.Y:
                case Keys.Control | Keys.Shift | Keys.Z: Redo(); return true;
                case Keys.Control | Keys.S: Complete(true); return true;
                default: return base.ProcessCmdKey(ref message, keyData);
            }
        }

        private int? TextAt(Point location)
        {
            using var graphics = CreateGraphics();
            for (int i = marks.Count - 1; i >= 0; i--)
            {
                var mark = marks[i];
                if (mark.Tool != Tool.Text) continue;
                using var font = Mark.TextFont(mark.SizeIndex);
                var size = graphics.MeasureString(mark.Text, font, PointF.Empty, StringFormat.GenericTypographic);
                var area = new RectangleF(mark.Anchor, size);
                area.Inflate(Pixels(3), Pixels(3));
                if (area.Contains(location)) return i;
            }
            return null;
        }

        private void StartText(Point location, int? index)
        {
            if (selection.Width < 8 || selection.Height < 8) return;
            var previous = index.HasValue ? marks[index.Value] : null;
            editingFont = Mark.TextFont(previous?.SizeIndex ?? sizeIndex);
            if (previous != null) location = new Point(previous.Anchor.X - 2, previous.Anchor.Y - 1);
            var box = new TextBox
            {
                Font = editingFont, ForeColor = previous?.Ink ?? Colors[colorIndex], BackColor = Surface,
                Text = previous?.Text ?? "",
                BorderStyle = BorderStyle.FixedSingle, AccessibleName = "输入标注文字"
            };
            int x = Math.Max(selection.Left, Math.Min(location.X, selection.Right - Math.Min(Pixels(70), selection.Width)));
            int y = Math.Max(selection.Top, Math.Min(location.Y, selection.Bottom - box.PreferredHeight));
            box.Location = new Point(x, y);
            box.Width = Math.Min(Pixels(240), selection.Right - x);
            textBox = box;
            editingTextIndex = index;
            Controls.Add(box);
            PositionTextEditor();
            box.Focus();
            Invalidate();
        }

        private void PositionTextEditor()
        {
            if (textBox == null) return;
            if (toolbar.Bounds.IntersectsWith(textBox.Bounds))
            {
                int margin = Pixels(8);
                if (textBox.Top >= toolbar.Height + 2 * margin)
                    toolbar.Top = textBox.Top - toolbar.Height - margin;
                else if (textBox.Bottom + toolbar.Height + 2 * margin <= ClientSize.Height)
                    toolbar.Top = textBox.Bottom + margin;
            }
            textBox.BringToFront();
        }

        private void UpdateTextStyle()
        {
            if (textBox != null && editingTextIndex == null)
            {
                var previousFont = editingFont;
                editingFont = Mark.TextFont(sizeIndex);
                textBox.Font = editingFont;
                previousFont.Dispose();
                textBox.ForeColor = Colors[colorIndex];
                textBox.Top = Math.Max(selection.Top, Math.Min(textBox.Top, selection.Bottom - textBox.Height));
                textBox.Focus();
            }
            else FinishText();
            UpdateToolbar();
        }

        private void FinishText(bool commit = true)
        {
            if (textBox == null) return;
            var box = textBox;
            textBox = null;
            var index = editingTextIndex;
            editingTextIndex = null;
            string text = box.Text.Trim();
            var anchor = new Point(box.Left + 2, box.Top + 1);
            Controls.Remove(box);
            box.Dispose();
            editingFont.Dispose();
            editingFont = null;
            Focus();
            Invalidate();
            if (!commit || text.Length == 0)
            {
                UpdateToolbar();
                return;
            }
            if (index is int existing)
            {
                if (text != marks[existing].Text) ReplaceMark(existing, marks[existing].WithText(text));
            }
            else
            {
                AddMark(new Mark(Tool.Text, new[] { anchor }, Colors[colorIndex], sizeIndex, text));
            }
        }

        private void AddMark(Mark mark)
        {
            int index = marks.Count;
            Record(() => marks.Add(mark), () => marks.RemoveAt(index));
        }

        private void ReplaceMark(int index, Mark replacement)
        {
            var previous = marks[index];
            Record(() => marks[index] = replacement, () => marks[index] = previous);
        }

        private void Record(Action apply, Action reverse)
        {
            apply();
            edits.Push((apply, reverse));
            undone.Clear();
            UpdateToolbar();
        }

        private void Undo()
        {
            if (origin.HasValue) return;
            FinishText();
            if (edits.Count > 0)
            {
                selectedRectangle = null;
                var edit = edits.Pop();
                edit.Reverse();
                undone.Push(edit);
                UpdateToolbar();
            }
        }

        private void Redo()
        {
            if (origin.HasValue) return;
            FinishText();
            if (undone.Count > 0)
            {
                selectedRectangle = null;
                var edit = undone.Pop();
                edit.Apply();
                edits.Push(edit);
                UpdateToolbar();
            }
        }

        private void ResetSelection()
        {
            FinishText(false);
            origin = null;
            boxDrag = null;
            selectedRectangle = null;
            stroke.Clear();
            Capture = false;
            selection = Rectangle.Empty;
            marks.Clear();
            edits.Clear();
            undone.Clear();
            Cursor = Cursors.Cross;
            UpdateToolbar();
        }

        private void Complete(bool save)
        {
            if (selection.IsEmpty || origin.HasValue) return;
            FinishText();
            try
            {
                if (save)
                {
                    using var dialog = new SaveFileDialog
                    {
                        Title = "保存截图", Filter = "PNG 图像 (*.png)|*.png", DefaultExt = "png",
                        FileName = "截图 " + DateTime.Now.ToString("yyyy-MM-dd HH-mm-ss") + ".png"
                    };
                    if (dialog.ShowDialog(this) != DialogResult.OK) return;
                    using var image = CaptureImage.Render(snapshot, selection, marks, mosaic);
                    CaptureImage.Save(image, dialog.FileName);
                }
                else
                {
                    using var image = CaptureImage.Render(snapshot, selection, marks, mosaic);
                    CaptureImage.Copy(image);
                }
                Close();
            }
            catch (Exception error) { ShowError(error); }
        }

        private void ShowError(Exception error) =>
            MessageBox.Show(this, error.Message, "随心截", MessageBoxButtons.OK, MessageBoxIcon.Warning);

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                mosaic?.Dispose();
                tips.Dispose();
            }
            base.Dispose(disposing);
            if (disposing)
            {
                editingFont?.Dispose();
                iconFont?.Dispose();
                labelFont?.Dispose();
            }
        }
    }
}
