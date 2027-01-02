using System.ComponentModel;
using AirCue.App.Services;
using AirCue.App.ViewModels;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace AirCue.App.Views;

/// <summary>
/// Surface #8: 3-step onboarding wizard + 5-check Windows Doctor card + 10s annotate-only first run.
/// </summary>
public sealed partial class OnboardingDoctorView : UserControl
{
    private OnboardingDoctorViewModel? _viewModel;
    private CancellationTokenSource? _demoCts;

    /// <summary>Raised when onboarding finishes.</summary>
    public event EventHandler? Completed;

    /// <summary>Initializes the onboarding control.</summary>
    public OnboardingDoctorView()
    {
        InitializeComponent();
        Unloaded += OnUnloaded;
    }

    /// <summary>Binds this control to the application host.</summary>
    public void BindHost(AirCueAppHost host)
    {
        ArgumentNullException.ThrowIfNull(host);
        if (_viewModel is not null)
        {
            _viewModel.PropertyChanged -= OnViewModelPropertyChanged;
        }

        _viewModel = new OnboardingDoctorViewModel(host);
        _viewModel.PropertyChanged += OnViewModelPropertyChanged;
        _viewModel.Completed += (_, _) => Completed?.Invoke(this, EventArgs.Empty);
        SyncStepVisuals();
    }

    private void OnViewModelPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        DispatcherQueue.TryEnqueue(SyncStepVisuals);
    }

    private void SyncStepVisuals()
    {
        if (_viewModel is null)
        {
            return;
        }

        Step0Panel.Visibility = _viewModel.IsStep0 ? Visibility.Visible : Visibility.Collapsed;
        Step1Panel.Visibility = _viewModel.IsStep1 ? Visibility.Visible : Visibility.Collapsed;
        Step2Panel.Visibility = _viewModel.IsStep2 ? Visibility.Visible : Visibility.Collapsed;
        BackButton.IsEnabled = _viewModel.CanGoBack;
        NextButton.Content = _viewModel.NextButtonLabel;
        WizardStatusText.Text = _viewModel.StatusText;
        FirstRunCountdownText.Text = _viewModel.FirstRunCountdownLabel;
        StartFirstRunButton.IsEnabled = !_viewModel.IsFirstRunActive;
        RunDoctorButton.IsEnabled = !_viewModel.IsRunningDoctor;
    }

    private async void OnRunDoctorClick(object sender, RoutedEventArgs e)
    {
        _ = sender;
        _ = e;
        if (_viewModel is null)
        {
            return;
        }

        await _viewModel.RunDoctorAsync();
        DoctorItemsPanel.Children.Clear();
        foreach (var item in _viewModel.DoctorChecks)
        {
            string tag = item.Status switch
            {
                DoctorCheckStatus.Pass => "通过",
                DoctorCheckStatus.Warning => "提示",
                DoctorCheckStatus.Fail => "需处理",
                _ => "待检",
            };

            DoctorItemsPanel.Children.Add(new Border
            {
                CornerRadius = new CornerRadius(8),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(10),
                Child = new StackPanel
                {
                    Spacing = 4,
                    Children =
                    {
                        new TextBlock
                        {
                            Text = $"[{tag}] {item.Title} — {item.Summary}",
                            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                            FontSize = 12.5,
                            TextWrapping = TextWrapping.Wrap,
                        },
                        new TextBlock
                        {
                            Text = item.Detail,
                            FontSize = 11.5,
                            Opacity = 0.78,
                            TextWrapping = TextWrapping.Wrap,
                        },
                    },
                },
            });
        }
        DoctorStatusText.Text = _viewModel.StatusText;
    }

    private async void OnStartFirstRunClick(object sender, RoutedEventArgs e)
    {
        _ = sender;
        _ = e;
        if (_viewModel is null)
        {
            return;
        }

        _demoCts?.Cancel();
        _demoCts?.Dispose();
        _demoCts = new CancellationTokenSource();
        await _viewModel.StartAnnotateOnlyFirstRunAsync(_demoCts.Token);
    }

    private void OnBackClick(object sender, RoutedEventArgs e)
    {
        _ = sender;
        _ = e;
        _viewModel?.GoBack();
    }

    private async void OnNextClick(object sender, RoutedEventArgs e)
    {
        _ = sender;
        _ = e;
        if (_viewModel is null)
        {
            return;
        }

        bool enterDoctor = _viewModel.CurrentStep == 0;
        NextButton.IsEnabled = false;
        try
        {
            await _viewModel.GoNextOrCompleteAsync();
        }
        finally
        {
            if (IsLoaded) NextButton.IsEnabled = true;
        }
        if (enterDoctor && _viewModel.DoctorChecks.Count == 0)
        {
            OnRunDoctorClick(sender, e);
        }
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        _ = sender;
        _ = e;
        _demoCts?.Cancel();
        _demoCts?.Dispose();
        _demoCts = null;
    }
}
