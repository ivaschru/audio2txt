using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace Audio2TXT;

public partial class MainWindow
{
    // Только одна раскрытая строка. Храним состояние в окне, чтобы оно
    // не попадало ни в файл библиотеки, ни в синхронизацию с кабинетом.
    private Grid? swipeRow;
    private Button? trashButton;
    private TouchDevice? swipeFinger;
    private Point swipeOrigin;
    private RecordingSwipe? swipe;
    private TranslateTransform? slide;

    // Касание или щелчок вне корзины закрывает её, не поглощая команду
    // соседней строки. WPF может дублировать первое касание событием мыши.
    private void CloseOutsideSwipe(object? sender, InputEventArgs e)
    {
        if (trashButton == null || (swipeFinger != null && e is MouseEventArgs)) return;
        if (e.OriginalSource is Visual target &&
            (target == trashButton || trashButton.IsAncestorOf(target))) return;
        CloseSwipe();
    }

    private void SwipeStarted(object sender, TouchEventArgs e)
    {
        // Нажатие уже открытой кнопки обрабатывает сама кнопка.
        if (trashButton != null) return;
        var row = (Grid)sender;
        if (row.DataContext is not Recording item || busy.Contains(item.Id)) return;
        var strip = (Grid)row.Children[0];
        swipeRow = row;
        trashButton = strip.Children.OfType<Button>().Single();
        swipe = new RecordingSwipe(strip.ColumnDefinitions[1].ActualWidth);
        swipeOrigin = e.GetTouchPoint(Recordings).Position;
        swipeFinger = e.TouchDevice;
        strip.RenderTransform = slide = new TranslateTransform();
    }

    private void SwipeMoved(object sender, TouchEventArgs e)
    {
        if (swipeFinger != e.TouchDevice || swipe == null) return;
        var delta = e.GetTouchPoint(Recordings).Position - swipeOrigin;
        swipe.Move(delta.X, delta.Y);
        if (swipe.Vertical) { CloseSwipe(); return; }
        if (!swipe.Horizontal) return;

        // До определения направления не мешаем обычному касанию и штатной
        // прокрутке ScrollViewer. Захват нужен только при движении вбок,
        // когда палец может покинуть границы строки до отпускания.
        e.Handled = true;
        if (swipeFinger.Captured != Recordings && !Recordings.CaptureTouch(swipeFinger))
        {
            CloseSwipe();
            return;
        }
        trashButton!.Visibility = Visibility.Visible;
        slide!.X = swipe.Offset;
    }

    private void SwipeEnded(object sender, TouchEventArgs e)
    {
        if (swipeFinger != e.TouchDevice || swipe == null) return;
        e.Handled = swipe.Horizontal;
        if (!swipe.Reveal) { CloseSwipe(); return; }
        swipeFinger = null;
        Recordings.ReleaseTouchCapture(e.TouchDevice);
        slide!.X = -swipe.Width;
        trashButton!.IsEnabled = true;
    }

    private void CloseSwipe()
    {
        // ReleaseTouchCapture вызывает LostTouchCapture синхронно.
        var finger = swipeFinger;
        swipeFinger = null;
        if (finger?.Captured == Recordings) Recordings.ReleaseTouchCapture(finger);
        if (slide != null) slide.X = 0;
        if (trashButton != null)
        {
            trashButton.Visibility = Visibility.Hidden;
            trashButton.IsEnabled = false;
        }
        swipeRow = null;
        slide = null;
        trashButton = null;
        swipe = null;
    }

    private void SwipeLost(object sender, TouchEventArgs e)
    {
        if (e.OriginalSource == Recordings && swipeFinger == e.TouchDevice) CloseSwipe();
    }

    // WPF переиспользует строку при прокрутке и обновлении коллекции.
    // Действие предыдущей записи не должно перейти на новую запись.
    private void SwipeRecycled(object sender, DependencyPropertyChangedEventArgs e)
    {
        if (sender == swipeRow) CloseSwipe();
    }

    private void SwipeUnloaded(object sender, RoutedEventArgs e)
    {
        if (sender == swipeRow) CloseSwipe();
    }

    private void ListScrolled(object sender, ScrollChangedEventArgs e)
    {
        if (e.VerticalChange != 0) CloseSwipe();
    }

    private void SwipeTrashClick(object sender, RoutedEventArgs e)
    {
        // Свайп не меняет выбранную запись. Удаляем именно ту, на которой
        // нажали корзину. Общая и локальная корзины используют один обработчик.
        if (sender != trashButton || trashButton.DataContext is not Recording item) return;
        CloseSwipe();
        if (busy.Contains(item.Id)) { Status("Дождитесь завершения операции с записью."); return; }
        try { RemoveLocal(item); }
        catch (Exception ex) { Status(ex.Message); }
    }
}
