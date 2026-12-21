namespace Daypick;

// Built only with -p:DaypickSmoke=true. Never read an installed workspace.
sealed partial class Shell
{
    static IEnumerable<T> Descendants<T>(DependencyObject parent) where T:DependencyObject
    {
        for(int i=0;i<VisualTreeHelper.GetChildrenCount(parent);i++)
        {
            var child=VisualTreeHelper.GetChild(parent,i);
            if(child is T item)yield return item;
            foreach(var sub in Descendants<T>(child))yield return sub;
        }
    }
    public static void Smoke()
    {
        var lang=new Languages{Choice="zh-Hans"};
        var window=new Shell(Storage.Load(lang),lang);
        window.Show(); window.UpdateLayout();
        void Check(bool value,string condition)
        {
            if(!value)throw new Exception(condition);
        }
        Check(window.page==0 && window.left.IsVisible && !window.right.IsVisible,"Initial panel visibility");
        Check(Descendants<Border>(window.center).Count(b=>b.Width==256)>=3,"Board columns");
        var card=window.Scope().First();
        var teammate=window.Scope().Skip(1).First();
        window.w.State["account"]=Obj(new { user=new { id=101,login="test-zoe" } });
        card.Item["assignee"]=Obj(new { id=101,login="test-zoe" });
        teammate.Item["assignee"]=Obj(new { id=102,login="test-alice" });
        window.Render();window.UpdateLayout();
        Descendants<Button>(window.bar).Single(b=>b.ToolTip as string==lang.Get("按人员筛选"))
            .RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        var popup=window.assigneePicker ?? throw new Exception("Assignee filter popup");
        popup.Child.UpdateLayout();
        var choices=Descendants<CheckBox>(popup.Child).ToArray();
        Check(choices.Length==2 && System.Windows.Automation.AutomationProperties.GetName(choices[0])=="@test-zoe",
            "Signed-in account first in assignee choices");
        choices[0].IsChecked=true;
        choices[0].RaiseEvent(new RoutedEventArgs(CheckBox.ClickEvent));
        Check(window.Scope().Single().Id==card.Id && popup.IsOpen,"Assignee filter keeps popup open");
        choices[1].IsChecked=true;
        choices[1].RaiseEvent(new RoutedEventArgs(CheckBox.ClickEvent));
        Check(window.Scope().Select(c=>c.Id).ToHashSet().SetEquals(new[]{card.Id,teammate.Id}),"Assignee multi-select");
        Descendants<Button>(popup.Child).Single(b=>b.Content as string==lang.Get("清除筛选"))
            .RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Check(window.Scope().Count>2,"Clear assignee filter");
        popup.IsOpen=false;
        window.w.State.Remove("account");
        window.Inspect(card);window.UpdateLayout();
        Check(window.left.ActualWidth==244 && window.right.ActualWidth==244,"Panel dimensions");
        var field=Descendants<TextBox>(window.right).First(t=>t.Text==card.Item.Text("title"));
        field.Text="Native title";
        foreach(var language in new[]{"zh-Hant","en","zh-Hans"})
        {
            lang.Choice=language;window.Render();
            foreach(var page in new[]{1,2,3,0})
            {
                window.UpdateLayout();
                Descendants<Button>(window.bar).Single(b=>b.ToolTip as string==lang.Get(window.pages[page]))
                    .RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                window.UpdateLayout();
                Check(window.page==page && window.right.IsVisible,"Shared inspector");
            }
        }
        window.Width=950;window.UpdateLayout();
        Check(window.left.Visibility==Visibility.Collapsed && window.right.IsVisible,"Narrow layout");
        window.Close();
        var restarted=Storage.Load(lang);
        Check(Cards(restarted.Current).Single(c=>c.Id==card.Id).Item.Text("title")=="Native title","Inspector persistence");
        var previous = Obj(new { sessionId = Id(), token = Id(), refreshToken = Id(), user = new { id = 12 } });
        restarted.State["account"] = previous;
        Storage.Save(restarted);
        var next = previous.DeepClone().AsObject();
        next["token"] = Id();
        next["refreshToken"] = Id();
        restarted.State["inProgressEdit"] = true;
        Check(Storage.ReplaceLogin(restarted, previous, next), "DPAPI renewal");
        var saved = Storage.Load(lang);
        Check(GitHub.SameSession(saved.State["account"], next) && saved.State["inProgressEdit"] == null,
            "Only credentials changed on disk");
        Check(!Storage.ReplaceLogin(restarted, previous, next), "Spent credential rejected");
        saved.State.Remove("account");
        Storage.Save(saved);
        Check(!Storage.ReplaceLogin(restarted, next, previous) && Storage.Load(lang).User == null,
            "Logout survives late response");
        Console.WriteLine("PASS Windows layout, four views, language changes, inspector and DPAPI restart");
    }
}
