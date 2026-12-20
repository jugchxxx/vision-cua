using System;
using System.Runtime.InteropServices;

namespace VisionCUA
{
    /// <summary>
    /// Minimal pure-COM Windows UI Automation (UIAutomationCore.dll) interop — zero WPF dependency!
    /// Enables silent background Invoke / Toggle / Select / Value / MenuBar traversal and compact ax_hints.
    /// </summary>
    internal static class UIA
    {
        public static readonly Guid CLSID_CUIAutomation = new Guid("ff48dba4-60ef-4201-aa87-54103eef594e");

        // Property IDs
        public const int UIA_ControlTypePropertyId = 30003;
        public const int UIA_NamePropertyId = 30005;

        // ControlType IDs
        public const int UIA_ButtonControlTypeId = 50000;
        public const int UIA_CheckBoxControlTypeId = 50002;
        public const int UIA_ComboBoxControlTypeId = 50003;
        public const int UIA_EditControlTypeId = 50004;
        public const int UIA_HyperlinkControlTypeId = 50005;
        public const int UIA_ImageControlTypeId = 50006;
        public const int UIA_ListItemControlTypeId = 50007;
        public const int UIA_ListControlTypeId = 50008;
        public const int UIA_MenuControlTypeId = 50009;
        public const int UIA_MenuBarControlTypeId = 50010;
        public const int UIA_MenuItemControlTypeId = 50011;
        public const int UIA_RadioButtonControlTypeId = 50013;
        public const int UIA_ScrollBarControlTypeId = 50014;
        public const int UIA_SliderControlTypeId = 50015;
        public const int UIA_TabItemControlTypeId = 50019;
        public const int UIA_TextControlTypeId = 50020;
        public const int UIA_DocumentControlTypeId = 50030;
        public const int UIA_SplitButtonControlTypeId = 50031;
        public const int UIA_WindowControlTypeId = 50032;
        public const int UIA_PaneControlTypeId = 50033;
        public const int UIA_HeaderControlTypeId = 50034;
        public const int UIA_TableControlTypeId = 50036;
        public const int UIA_GroupControlTypeId = 50026;
        public const int UIA_DataGridControlTypeId = 50028;
        public const int UIA_CustomControlTypeId = 50025;

        // Pattern IDs
        public const int UIA_InvokePatternId = 10000;
        public const int UIA_ValuePatternId = 10002;
        public const int UIA_ExpandCollapsePatternId = 10005;
        public const int UIA_SelectionItemPatternId = 10010;
        public const int UIA_TogglePatternId = 10015;

        // TreeScope
        public const int TreeScope_Children = 0x2;
        public const int TreeScope_Descendants = 0x4;

        public static string ControlTypeName(int id) => id switch
        {
            UIA_ButtonControlTypeId => "Button",
            UIA_CheckBoxControlTypeId => "CheckBox",
            UIA_ComboBoxControlTypeId => "ComboBox",
            UIA_EditControlTypeId => "Edit",
            UIA_HyperlinkControlTypeId => "Hyperlink",
            UIA_ImageControlTypeId => "Image",
            UIA_ListItemControlTypeId => "ListItem",
            UIA_ListControlTypeId => "List",
            UIA_MenuControlTypeId => "Menu",
            UIA_MenuBarControlTypeId => "MenuBar",
            UIA_MenuItemControlTypeId => "MenuItem",
            UIA_RadioButtonControlTypeId => "RadioButton",
            UIA_ScrollBarControlTypeId => "ScrollBar",
            UIA_SliderControlTypeId => "Slider",
            UIA_TabItemControlTypeId => "TabItem",
            UIA_TextControlTypeId => "Text",
            UIA_DocumentControlTypeId => "Document",
            UIA_SplitButtonControlTypeId => "SplitButton",
            UIA_WindowControlTypeId => "Window",
            UIA_PaneControlTypeId => "Pane",
            UIA_HeaderControlTypeId => "Header",
            UIA_TableControlTypeId => "Table",
            UIA_GroupControlTypeId => "Group",
            UIA_DataGridControlTypeId => "DataGrid",
            UIA_CustomControlTypeId => "Custom",
            _ => $"Control_{id}"
        };

        public static IUIAutomation? Create()
        {
            try
            {
                var type = Type.GetTypeFromCLSID(CLSID_CUIAutomation);
                if (type == null) return null;
                return Activator.CreateInstance(type) as IUIAutomation;
            }
            catch { return null; }
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct tagPOINT { public int x; public int y; }

        [StructLayout(LayoutKind.Sequential)]
        public struct tagRECT { public int left; public int top; public int right; public int bottom; }

        [ComImport, Guid("30cbe57d-d9d0-452a-ab13-7ac5ac4825ee"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        public interface IUIAutomation
        {
            int CompareElements(IUIAutomationElement el1, IUIAutomationElement el2);
            int CompareRuntimeIds(IntPtr runtimeId1, IntPtr runtimeId2);
            IUIAutomationElement GetRootElement();
            IUIAutomationElement? ElementFromHandle(IntPtr hwnd);
            IUIAutomationElement? ElementFromPoint(tagPOINT pt);
            IUIAutomationElement? GetFocusedElement();
            IUIAutomationElement GetRootElementBuildCache(IntPtr cacheRequest);
            IUIAutomationElement ElementFromHandleBuildCache(IntPtr hwnd, IntPtr cacheRequest);
            IUIAutomationElement ElementFromPointBuildCache(tagPOINT pt, IntPtr cacheRequest);
            IUIAutomationElement GetFocusedElementBuildCache(IntPtr cacheRequest);
            IUIAutomationTreeWalker CreateTreeWalker(IUIAutomationCondition pCondition);
            IUIAutomationTreeWalker ControlViewWalker { get; }
            IUIAutomationTreeWalker ContentViewWalker { get; }
            IUIAutomationTreeWalker RawViewWalker { get; }
            IUIAutomationCondition RawViewCondition { get; }
            IUIAutomationCondition ControlViewCondition { get; }
            IUIAutomationCondition ContentViewCondition { get; }
            IntPtr CreateCacheRequest();
            IUIAutomationCondition CreateTrueCondition();
            IUIAutomationCondition CreateFalseCondition();
            IUIAutomationCondition CreatePropertyCondition(int propertyId, [MarshalAs(UnmanagedType.Struct)] object value);
        }

        [ComImport, Guid("352ffba8-0973-437c-a61f-f64cafd81df9"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        public interface IUIAutomationCondition { }

        [ComImport, Guid("4042c624-389c-4afc-a630-9df854a541fc"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        public interface IUIAutomationTreeWalker
        {
            IUIAutomationElement? GetParentElement(IUIAutomationElement element);
            IUIAutomationElement? GetFirstChildElement(IUIAutomationElement element);
            IUIAutomationElement? GetLastChildElement(IUIAutomationElement element);
            IUIAutomationElement? GetNextSiblingElement(IUIAutomationElement element);
            IUIAutomationElement? GetPreviousSiblingElement(IUIAutomationElement element);
            IUIAutomationElement? NormalizeElement(IUIAutomationElement element);
        }

        [ComImport, Guid("14314595-b4bc-4055-95f2-58f2e42c9855"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        public interface IUIAutomationElementArray
        {
            int Length { get; }
            IUIAutomationElement GetElement(int index);
        }

        [ComImport, Guid("d22108aa-8ac5-49a5-837b-37bbb3d7591e"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        public interface IUIAutomationElement
        {
            void SetFocus();
            IntPtr GetRuntimeId();
            IUIAutomationElement? FindFirst(int scope, IUIAutomationCondition condition);
            IUIAutomationElementArray? FindAll(int scope, IUIAutomationCondition condition);
            IUIAutomationElement? FindFirstBuildCache(int scope, IUIAutomationCondition condition, IntPtr cacheRequest);
            IUIAutomationElementArray? FindAllBuildCache(int scope, IUIAutomationCondition condition, IntPtr cacheRequest);
            IUIAutomationElement BuildUpdatedCache(IntPtr cacheRequest);
            [return: MarshalAs(UnmanagedType.Struct)] object GetCurrentPropertyValue(int propertyId);
            [return: MarshalAs(UnmanagedType.Struct)] object GetCurrentPropertyValueEx(int propertyId, int ignoreDefaultValue);
            [return: MarshalAs(UnmanagedType.Struct)] object GetCachedPropertyValue(int propertyId);
            [return: MarshalAs(UnmanagedType.Struct)] object GetCachedPropertyValueEx(int propertyId, int ignoreDefaultValue);
            [return: MarshalAs(UnmanagedType.IUnknown)] object? GetCurrentPatternAs(int patternId, in Guid riid);
            [return: MarshalAs(UnmanagedType.IUnknown)] object? GetCachedPatternAs(int patternId, in Guid riid);
            [return: MarshalAs(UnmanagedType.IUnknown)] object? GetCurrentPattern(int patternId);
            [return: MarshalAs(UnmanagedType.IUnknown)] object? GetCachedPattern(int patternId);
            IUIAutomationElement GetCachedParent();
            IUIAutomationElementArray GetCachedChildren();
            int CurrentProcessId { get; }
            int CurrentControlType { get; }
            string CurrentLocalizedControlType { [return: MarshalAs(UnmanagedType.BStr)] get; }
            string CurrentName { [return: MarshalAs(UnmanagedType.BStr)] get; }
            string CurrentAcceleratorKey { [return: MarshalAs(UnmanagedType.BStr)] get; }
            string CurrentAccessKey { [return: MarshalAs(UnmanagedType.BStr)] get; }
            int CurrentHasKeyboardFocus { get; }
            int CurrentIsKeyboardFocusable { get; }
            int CurrentIsEnabled { get; }
            string CurrentAutomationId { [return: MarshalAs(UnmanagedType.BStr)] get; }
            string CurrentClassName { [return: MarshalAs(UnmanagedType.BStr)] get; }
            string CurrentHelpText { [return: MarshalAs(UnmanagedType.BStr)] get; }
            int CurrentCulture { get; }
            int CurrentIsControlElement { get; }
            int CurrentIsContentElement { get; }
            int CurrentIsPassword { get; }
            IntPtr CurrentNativeWindowHandle { get; }
            string CurrentItemType { [return: MarshalAs(UnmanagedType.BStr)] get; }
            int CurrentIsOffscreen { get; }
            int CurrentOrientation { get; }
            string CurrentFrameworkId { [return: MarshalAs(UnmanagedType.BStr)] get; }
            int CurrentIsRequiredForForm { get; }
            string CurrentItemStatus { [return: MarshalAs(UnmanagedType.BStr)] get; }
            tagRECT CurrentBoundingRectangle { get; }
        }

        [ComImport, Guid("fb377fbe-8ea6-46d5-9c73-6499642d3059"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        public interface IUIAutomationInvokePattern
        {
            void Invoke();
        }

        [ComImport, Guid("a94cd8b1-0844-4cd6-9d2d-640537ab39e9"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        public interface IUIAutomationValuePattern
        {
            void SetValue([MarshalAs(UnmanagedType.BStr)] string val);
            string CurrentValue { [return: MarshalAs(UnmanagedType.BStr)] get; }
            int CurrentIsReadOnly { get; }
        }

        [ComImport, Guid("94cf8058-9b8d-4ab9-8bfd-4cd0a33c8c70"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        public interface IUIAutomationTogglePattern
        {
            void Toggle();
            int CurrentToggleState { get; }
        }

        [ComImport, Guid("a8efa66a-0fda-421a-9194-38021f3578ea"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        public interface IUIAutomationSelectionItemPattern
        {
            void Select();
            void AddToSelection();
            void RemoveFromSelection();
            int CurrentIsSelected { get; }
        }

        [ComImport, Guid("619be086-1f4e-4ee4-bafa-210128738730"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        public interface IUIAutomationExpandCollapsePattern
        {
            void Expand();
            void Collapse();
            int CurrentExpandCollapseState { get; }
        }
    }
}
