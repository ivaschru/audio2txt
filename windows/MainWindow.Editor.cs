using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;

namespace Audio2TXT;

public partial class MainWindow
{
    private Recording? editing;
    private readonly DispatcherTimer saveTyping = new() { Interval = TimeSpan.FromMilliseconds(400) };
    private readonly Stack<(Transcript Doc, int Index)> undo = new(), redo = new();
    private bool loadingRow, typing, unsaved;
    private int rowIndex;

    // Память меняется сразу, чтобы экспорт и параллельная синхронизация
    // видели набранные слова. Запись большого индекса объединяем на паузе.
    private bool FlushTyping()
    {
        saveTyping.Stop();
        typing = false;
        if (!unsaved) return true;
        try
        {
            library.Save();
            unsaved = false;
            if (AutoSyncVisible) syncEditsAfter = DateTimeOffset.UtcNow.AddSeconds(2);
            return true;
        }
        catch (Exception ex) { Status("Не удалось сохранить правки. " + ex.Message); return false; }
    }

    private void StopEditing()
    {
        FlushTyping();
        editing = null;
        undo.Clear();
        redo.Clear();
        EditBar.Visibility = Visibility.Collapsed;
        HideFind(this, new RoutedEventArgs());
        EditButton.Content = "Изменить";
        Draft.Clear();
    }

    private void CueMenu(object sender, MouseButtonEventArgs e)
    {
        if (e.OriginalSource is not DependencyObject source ||
            ItemsControl.ContainerFromElement(TranscriptRows, source) is not ListBoxItem row ||
            row.DataContext is not ReadingParagraph paragraph) return;
        Menu(row, ("Изменить реплику", () =>
        {
            TranscriptRows.SelectedItem = paragraph;
            if (editing == null) EditClick(this, new RoutedEventArgs());
            else Draft.Focus();
        }), ("Копировать реплику", () => Clipboard.SetText(paragraph.Text)));
        e.Handled = true;
    }

    private void EditClick(object sender, RoutedEventArgs e)
    {
        if (editing != null) { StopEditing(); Refresh(true); return; }
        if (Item is not { } row || row.Working?.Cues.Count is not > 0) return;
        editing = row;
        RecognizePanel.IsExpanded = false;
        EditButton.Content = "Готово";
        EditBar.Visibility = Visibility.Visible;
        if (TranscriptRows.SelectedItem == null && TranscriptRows.Items.Count == 0)
            HideFind(this, new RoutedEventArgs());
        ShowRow(DocumentIndex(TranscriptRows.SelectedItem ?? TranscriptRows.Items[0]));
    }

    private int DocumentIndex(object row) => Array.IndexOf((ReadingParagraph[])TranscriptRows.ItemsSource, row);

    private void ShowRow(int index)
    {
        if (editing == null || TranscriptRows.ItemsSource is not ReadingParagraph[] { Length: > 0 } rows) return;
        loadingRow = true;
        rowIndex = Math.Clamp(index, 0, rows.Length - 1);
        var row = rows[rowIndex];
        if (SearchRow.Visibility == Visibility.Visible) FilterRows(row);
        TranscriptRows.SelectedItem = row;
        TranscriptRows.ScrollIntoView(row);
        Draft.Text = row.Text;
        Draft.Focus();
        Draft.CaretIndex = Draft.Text.Length;
        loadingRow = false;
    }

    private void ChooseRow(object sender, SelectionChangedEventArgs e)
    {
        if (loadingRow || editing == null || TranscriptRows.SelectedIndex < 0) return;
        FlushTyping();
        ShowRow(DocumentIndex(TranscriptRows.SelectedItem));
    }

    private void Typed(object sender, TextChangedEventArgs e)
    {
        if (loadingRow || editing == null || Item != editing || editing.Editable is not { } doc ||
            TranscriptRows.SelectedItem is not ReadingParagraph current) return;
        if (!typing) undo.Push((doc, rowIndex));
        typing = unsaved = true;
        redo.Clear();
        var cue = doc.Cues[rowIndex] with { Text = Draft.Text };
        editing.WriteText(doc.Replace(rowIndex, cue));
        displayedDocument = Text;
        current.UpdateText(cue);
        if (SearchRow.Visibility == Visibility.Visible) FilterRows(current);
        saveTyping.Stop();
        saveTyping.Start();
        if (string.IsNullOrWhiteSpace(cue.Text)) Status("Пустая реплика сохранится на ПК. Для отправки заполните её.");
        else Status("Правки сохраняются на ПК.");
        UploadText.IsEnabled = !busy.Contains(editing.Id) && Text!.Empty < 0 && !editing.History.Conflict;
    }

    private void ApplyEdit(Transcript next, int index, bool remember = true)
    {
        if (editing == null || editing != Item || editing.Editable is not { } doc || next.Matches(doc)) return;
        if (remember) { undo.Push((doc, rowIndex)); redo.Clear(); }
        editing.WriteText(next);
        unsaved = true;
        FlushTyping();
        displayedDocument = Text;
        TranscriptRows.ItemsSource = ReadingParagraph.From(next, true).ToArray();
        ShowRow(index);
        HighlightPlayback(player.Position);
        Refresh(true);
    }

    private void StepHistory(Stack<(Transcript Doc, int Index)> from, Stack<(Transcript Doc, int Index)> to)
    {
        if (editing?.Editable is not { } doc || !from.TryPop(out var previous)) return;
        to.Push((doc, rowIndex));
        ApplyEdit(previous.Doc, previous.Index, false);
    }
    private void UndoEdit(object sender, RoutedEventArgs e) => StepHistory(undo, redo);
    private void RedoEdit(object sender, RoutedEventArgs e) => StepHistory(redo, undo);

    private void StructureClick(object sender, RoutedEventArgs e)
    {
        if (editing?.Editable is not { } doc) return;
        var index = rowIndex;
        int offset = Draft.CaretIndex;
        var options = new List<(string, Action)>
        {
            ("Разделить у курсора", () =>
            {
                try { ApplyEdit(doc.Split(index, offset), index + 1); }
                catch (InvalidDataException ex) { Status(ex.Message); }
            })
        };
        if (index + 1 < doc.Cues.Count) options.Add(("Объединить со следующей", () => ApplyEdit(doc.Join(index), index)));
        if (index > 0) options.Add(("Объединить с предыдущей", () => ApplyEdit(doc.Join(index - 1), index - 1)));
        Menu((Button)sender, options.ToArray());
    }

    private void SpeakerClick(object sender, RoutedEventArgs e)
    {
        if (editing?.Editable is not { } doc) return;
        int index = rowIndex;
        var cue = doc.Cues[index];
        var options = new List<(string, Action)>();
        void Assign(string? id) => ApplyEdit(doc.Replace(index, cue with { Speaker = id }), index);
        void Name(string? existing)
        {
            var dialog = Dialog(existing == null ? "Новый голос" : "Переименовать во всей записи", out var panel);
            var field = new TextBox { Text = existing == null ? "" : doc.SpeakerName(cue), Padding = new Thickness(5) };
            AutomationProperties.SetName(field, "Имя говорящего");
            panel.Children.Add(field);
            var save = new Button { Content = "Сохранить", IsDefault = true };
            panel.Children.Add(save);
            save.Click += (_, _) => { if (!string.IsNullOrWhiteSpace(field.Text)) dialog.DialogResult = true; };
            dialog.Loaded += (_, _) => { field.Focus(); field.SelectAll(); };
            if (dialog.ShowDialog() != true) return;
            var id = existing ?? Guid.NewGuid().ToString("N")[..24];
            var next = doc.Replace(index, cue with { Speaker = id });
            ApplyEdit(next with { Speakers = new(doc.Speakers) { [id] = Transcript.Clean(field.Text) } }, index);
        }
        options.Add(("Без имени", () => Assign(null)));
        foreach (var (id, name) in doc.Speakers) options.Add((name, () => Assign(id)));
        options.Add(("Новый голос…", () => Name(null)));
        if (cue.Speaker is string source)
        {
            options.Add(("Переименовать во всей записи…", () => Name(source)));
            foreach (var (id, name) in doc.Speakers.Where(x => x.Key != source))
                options.Add(($"Объединить все реплики с «{name}»", () => ApplyEdit(doc.MergeSpeakers(source, id), index)));
        }
        Menu((Button)sender, options.ToArray());
    }

    private void EditTime(object sender, RoutedEventArgs e)
    {
        if (editing?.Editable is not { } doc) return;
        int index = rowIndex, duration = editing.Duration;
        var dialog = Dialog("Границы реплики", out var panel);
        TextBox Input(string label, int ms)
        {
            panel.Children.Add(new TextBlock { Text = label });
            var field = new TextBox { Text = Transcript.Timecode(ms), Padding = new Thickness(6) };
            panel.Children.Add(field);
            AutomationProperties.SetName(field, label);
            return field;
        }
        var from = Input("Начало", doc.Cues[index].Start);
        var to = Input("Конец", doc.Cues[index].End);
        var error = new TextBlock { TextWrapping = TextWrapping.Wrap };
        panel.Children.Add(error);
        var save = new Button { Content = "Применить", IsDefault = true };
        panel.Children.Add(save);
        save.Click += (_, _) =>
        {
            try { ApplyEdit(doc.Retimed(index, from.Text, to.Text, duration), index); dialog.DialogResult = true; }
            catch (InvalidDataException ex) { error.Text = ex.Message; }
        };
        dialog.ShowDialog();
    }

    private static bool HasAlternatives(Recording row) => row.History is { Conflict: true } or
        { Preview: not null } or { Previous: not null } or { Original: not null } ||
        row.Cabinet != null && row.Local != null && !row.Local.Matches(row.Cabinet);

    private void VersionsClick(object sender, RoutedEventArgs e)
    {
        if (Item is not { } row || row.Editable is not { } working) return;
        StopEditing();
        var history = row.History;
        var choices = new List<(string Title, Transcript Document)>();
        void Add(string name, Transcript? doc)
        {
            if (doc != null && !choices.Any(x => x.Document.Matches(doc))) choices.Add((name, doc));
        }
        if (history.Conflict) Add("Из кабинета", row.Cabinet?.Editable(row.DocumentVersion > 0));
        Add("Повторная расшифровка", history.Preview);
        Add("Оригинал", history.Original);
        Add("Предыдущий вариант", history.Previous);
        if (row.Cabinet != null && row.Local != null && !row.Local.Matches(row.Cabinet))
            Add("Сохранённая на ПК", row.Local.Editable(row.LocalEdited));
        if (choices.Count == 0) return;

        var dialog = Dialog("Сравнение версий", out var panel);
        dialog.Width = Math.Min(940, SystemParameters.WorkArea.Width * .9);
        var select = new ComboBox { ItemsSource = choices.Select(x => x.Title), SelectedIndex = 0 };
        AutomationProperties.SetName(select, "Вариант для сравнения");
        panel.Children.Add(select);
        var columns = new System.Windows.Controls.Primitives.UniformGrid { Columns = 2,
            Height = Math.Min(430, SystemParameters.WorkArea.Height * .5) };
        TextBox Column(string name)
        {
            var field = new TextBox { IsReadOnly = true, TextWrapping = TextWrapping.Wrap, Padding = new Thickness(10),
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Margin = new Thickness(2, 8, 2, 8) };
            AutomationProperties.SetName(field, name);
            columns.Children.Add(field);
            return field;
        }
        var left = Column("Рабочий текст");
        var right = Column("Выбранный вариант");
        panel.Children.Add(columns);
        var controls = new WrapPanel();
        panel.Children.Add(controls);
        Transcript? chosen = null;
        void Command(string title, Action run)
        {
            var button = new Button { Content = title };
            button.Click += (_, _) => run();
            controls.Children.Add(button);
        }
        void Pick(Transcript value) { chosen = value; dialog.DialogResult = true; }
        void ShowVersion()
        {
            var other = choices[select.SelectedIndex];
            controls.Children.Clear();
            if (history.Conflict && select.SelectedIndex == 0 && history.Disputed is { Count: > 0 } indexes)
            {
                // Независимые изменения уже объединены. Выбор справа меняет
                // только указанную спорную строку, сохраняя остальные.
                var result = working;
                int at = 0;
                void ShowConflict()
                {
                    int i = indexes[at];
                    string Caption(string name, Transcript doc) => $"{name} · {at + 1} из {indexes.Count}\n" +
                        $"{doc.Cues[i].Time}  {doc.SpeakerName(doc.Cues[i])}\n\n{doc.Cues[i].Text}";
                    left.Text = Caption("Рабочий текст", working);
                    right.Text = Caption(other.Title, other.Document);
                }
                void Take(bool theirs)
                {
                    int i = indexes[at];
                    if (theirs) result = result.Replace(i, other.Document.Cues[i]);
                    if (++at == indexes.Count) Pick(result); else ShowConflict();
                }
                ShowConflict();
                Command("Оставить мою реплику", () => Take(false));
                Command("Взять из кабинета", () => Take(true));
            }
            else
            {
                left.Text = "Рабочий текст\n\n" + TranscriptExport.Plain(working, true, true, true);
                right.Text = other.Title + "\n\n" + TranscriptExport.Plain(other.Document, true, true, true);
                Command("Оставить мой текст", () => Pick(working));
                Command("Применить вариант", () => Pick(other.Document));
            }
        }
        select.SelectionChanged += (_, _) => ShowVersion();
        ShowVersion();
        var snapshot = Text;
        var remoteSnapshot = row.Cabinet;
        var comparedPreview = history.Preview;
        if (dialog.ShowDialog() != true || chosen == null) return;
        // ShowDialog запускает вложенный цикл WPF. В нём мог завершиться
        // сетевой запрос, тогда старый выбор неприменим к новому документу.
        if (Item != row || Text != snapshot || row.Cabinet != remoteSnapshot || history.Preview != comparedPreview) { Status("Версия изменилась. Откройте сравнение ещё раз."); return; }
        if (chosen == working && !history.Conflict)
        {
            if (choices[select.SelectedIndex].Document == history.Preview) history.Preview = null;
        }
        else row.Resolve(chosen);
        unsaved = true;
        FlushTyping();
        Refresh(true);
    }

    private void FindClick(object sender, RoutedEventArgs e)
    {
        SearchRow.Visibility = Visibility.Visible;
        FilterRows();
        Needle.Focus();
        Needle.SelectAll();
    }
    private void HideFind(object sender, RoutedEventArgs e)
    {
        SearchRow.Visibility = Visibility.Collapsed;
        Needle.Clear();
        if (TranscriptRows.Items.Filter != null) TranscriptRows.Items.Filter = null;
    }

    private void SearchChanged(object sender, TextChangedEventArgs e)
    {
        if (SearchRow.Visibility == Visibility.Visible) FilterRows();
    }

    private void FilterRows(ReadingParagraph? editingRow = null)
    {
        if (TranscriptRows.ItemsSource is not ReadingParagraph[] rows) return;
        var query = Needle.Text.Trim();
        // Фильтр WPF работает только с представлением. Полный массив остаётся
        // доступен плееру, иначе при наложениях подсветится чужая реплика.
        // Если активная строка перестала совпадать при наборе, оставляем её
        // видимой до перехода к следующей. В счётчик идут только совпадения.
        bool wasLoading = loadingRow;
        loadingRow = true;
        try
        {
            if (editing != null && editingRow == null) editingRow = rows.ElementAtOrDefault(rowIndex);
            TranscriptRows.Items.Filter = query.Length == 0 ? null :
                value => value == editingRow || ((ReadingParagraph)value).MatchesQuery(query);
            int count = TranscriptRows.Items.Count;
            if (editingRow != null && !editingRow.MatchesQuery(query)) count--;
            MatchCount.Text = count == 0 ? "Нет совпадений" : $"{count} из {rows.Length}";
        }
        finally { loadingRow = wasLoading; }
    }

    private void FindKeys(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter) { e.Handled = true; NextMatch(sender, e); }
    }
    private void NextMatch(object sender, RoutedEventArgs e)
    {
        var query = Needle.Text.Trim();
        if (query.Length == 0) return;
        var items = TranscriptRows.Items;
        for (int step = 1; step <= items.Count; step++)
        {
            var row = (ReadingParagraph)items[(TranscriptRows.SelectedIndex + step) % items.Count];
            if (!row.MatchesQuery(query)) continue;
            TranscriptRows.SelectedItem = row;
            TranscriptRows.ScrollIntoView(row);
            Needle.Focus();
            return;
        }
        Status("Совпадений нет.");
    }
}
