import React from 'react';
import { act, create, type ReactTestRenderer } from 'react-test-renderer';
import { Image, Text, TextInput, TouchableOpacity } from 'react-native';
import PreferencesScreen from '../features/settings/PreferencesScreen';

jest.mock('react-native', () => ({
  Image:'Image', View:'View', Text:'Text', TextInput:'TextInput',
  ScrollView:'ScrollView', TouchableOpacity:'TouchableOpacity',
  KeyboardAvoidingView:'KeyboardAvoidingView', Platform:{OS:'android'},
  StyleSheet:{create:(v:unknown)=>v, absoluteFill:{}},
}));
jest.mock('../shared/ui/SettingsHeader',()=>({SettingsHeader:'Header'}));
jest.mock('../config/index',()=>({server_config:{BASE_URL:'https://example.invalid'}}));
jest.mock('react-native-safe-area-context',()=>({useSafeAreaInsets:()=>({top:0,bottom:0})}));

test('部分拒绝保留草稿，解除后仍可修改，只重查丢失的响应', async()=>{
  const original=global.fetch;
  const api=jest.fn();
  global.fetch=api;
  const reply=(data:object)=>({ok:true,json:async()=>data});
  const effective={address:'小林',agreement:'一起学音乐'};
  api.mockResolvedValueOnce(reply({revision:'1',effective:{agreement:effective.agreement}}))
    .mockRejectedValueOnce(new Error('断线'))
    .mockResolvedValueOnce(reply({revision:'2',effective,source:'tianyi',message:'小林，恋人不行哦',
       decisions:{address:'accepted',proposal:'rejected'}}))
    .mockResolvedValueOnce(reply({revision:'3',effective:{address:'小林'},source:'system',code:'CLEARED',message:'已解除'}));
  let ui!:ReactTestRenderer;
  const inputs=()=>ui.root.findAllByType(TextInput);
  const press=async(label:string)=>{
    const button=ui.root.findAllByType(TouchableOpacity).find(b=>b.findByType(Text).props.children===label)!;
    await act(async()=>{await button.props.onPress();});
  };
  try {
    await act(async()=>{ui=create(<PreferencesScreen session={{username:'test',token:'test',serverUrl:''}} onClose={()=>{}}/>);});
    act(()=>{inputs()[0].props.onChangeText('小林');inputs()[3].props.onChangeText('做我的恋人');});
    await press('提交本次修改');
    expect(ui.root.findAllByType(Image)).toHaveLength(1);
    expect(JSON.parse(api.mock.calls[1][1].body).request_id).toBe(JSON.parse(api.mock.calls[2][1].body).request_id);
    expect(api.mock.calls[2][0]).toMatch(/result$/);
    await press('解除约定');
    expect(inputs()[3].props.value).toBe('做我的恋人');
    expect(ui.root.findAllByType(Image)).toHaveLength(0);
    expect(JSON.parse(api.mock.calls[3][1].body).target).toBe('agreement');
  } finally {
    global.fetch=original;
    act(()=>ui?.unmount());
  }
});
