'use strict';

const api = require('../../utils/api');
const auth = require('../../utils/auth');

Page({
  data: {
    mode: 'login',          // login | setup | join
    base: '',
    username: '',
    password: '',
    name: '',
    token: '',
    tokenRequired: false,
    canSwitch: false,       // 已初始化时允许从登录切到初始化？仅未初始化才切
    initialized: false,
    busy: false,
    error: '',
    title: '好久不见，亲爱的',
    subtitle: '登录，继续书写属于你们的故事。',
    submitText: '回到我们的小世界'
  },

  onLoad(options) {
    const base = api.getBase();
    this.setData({ base, inviteToken: (options && options.invite) || '' });
    // 已带有效令牌 → 直接进首页
    if (api.hasToken() && base) {
      auth.fetchMe().then(me => {
        if (me) wx.switchTab({ url: '/pages/home/home' });
      });
    }
    if (base) this.probe();
  },

  // 探测空间状态，决定三态
  async probe() {
    const base = (this.data.base || '').trim();
    if (!base) return;
    try {
      api.setBase(base);
      const status = await auth.fetchStatus();
      const initialized = !!status.initialized;
      this.setData({
        initialized,
        tokenRequired: !!status.setup_token_required,
        canSwitch: initialized
      });
      if (!initialized) {
        this.setMode('setup');
      } else if (this.data.mode === 'setup' || this.data.mode === 'join') {
        if (!this.data.inviteToken) this.setMode('login');
      }
    } catch (e) {
      this.setData({ error: '连接服务器失败：' + e.message });
    }
  },

  setMode(mode) {
    const map = {
      login: { title: '好久不见，亲爱的', subtitle: '登录，继续书写属于你们的故事。', submitText: '回到我们的小世界' },
      setup: { title: '开启我们的小世界', subtitle: '先创建你的账号，再邀请另一半入住。', submitText: '创建恋爱空间' },
      join: { title: '赴一场两个人的约定', subtitle: '你的另一半正在这个小世界里等你。', submitText: '接受邀请，成为我们' }
    };
    const m = map[mode];
    this.setData({ mode, error: '', title: m.title, subtitle: m.subtitle, submitText: m.submitText });
  },

  switchToLogin() {
    this.setMode('login');
  },

  switchToSetup() {
    this.setMode('setup');
  },

  onBaseInput(e) { this.setData({ base: e.detail.value, error: '' }); },
  onUsernameInput(e) { this.setData({ username: e.detail.value, error: '' }); },
  onPasswordInput(e) { this.setData({ password: e.detail.value, error: '' }); },
  onNameInput(e) { this.setData({ name: e.detail.value, error: '' }); },
  onTokenInput(e) { this.setData({ token: e.detail.value, error: '' }); },

  validate() {
    const { base, username, password, name, mode } = this.data;
    if (!/^https?:\/\//.test((base || '').trim())) {
      return '请填写以 http:// 或 https:// 开头的服务器地址';
    }
    if (!/^[a-zA-Z0-9_.@-]{3,40}$/.test(username || '')) {
      return '账号需为 3-40 位英文、数字或 _ . @ -';
    }
    if ((password || '').length < auth.PASSWORD_MIN) {
      return '密码至少 ' + auth.PASSWORD_MIN + ' 个字符';
    }
    if (mode !== 'login' && !(name || '').trim()) {
      return '请填写你的昵称';
    }
    if (mode === 'join' && !(this.data.token || '').trim()) {
      return '请填写邀请码或邀请链接';
    }
    return '';
  },

  async submit() {
    if (this.data.busy) return;
    const err = this.validate();
    if (err) {
      this.setData({ error: err });
      return;
    }
    this.setData({ busy: true, error: '' });
    try {
      api.setBase(this.data.base.trim());
      let token = (this.data.token || '').trim();
      // 兼容粘贴完整邀请链接
      if (this.data.mode === 'join' && token.indexOf('invite=') >= 0) {
        const m = token.match(/invite=([^&]+)/);
        if (m) token = decodeURIComponent(m[1]);
      }
      const form = {
        username: (this.data.username || '').trim(),
        password: this.data.password,
        name: (this.data.name || '').trim(),
        token: this.data.mode === 'join' ? token : (this.data.tokenRequired ? token : '')
      };
      await auth.submitAuth(this.data.mode, form);
      wx.switchTab({ url: '/pages/home/home' });
    } catch (e) {
      this.setData({ error: e.message || '操作失败，请重试' });
    } finally {
      this.setData({ busy: false });
    }
  }
});
